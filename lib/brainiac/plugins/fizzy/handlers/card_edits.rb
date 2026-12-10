# frozen_string_literal: true

module Brainiac
  module Plugins
    module Fizzy
      # Catches a card title/body edit made while an agent was working.
      #
      # New comments already reach the agent: the comment webhook supersedes or queues a
      # follow-up for the running session. A card edit has no webhook, so agents used to be
      # told to re-fetch the card before every comment. Instead, the card details shown to an
      # agent are remembered here, compared against the card when its session ends, and the
      # agent is only woken again when they differ.
      module CardEdits
        SNAPSHOTS = {}
        MUTEX = Mutex.new

        class << self
          # Remember the card details an agent was shown. Blank details (a failed fetch) are
          # ignored so they can't be mistaken for an edit later.
          def remember(card_number, agent_name, details)
            return if details.to_s.strip.empty?

            MUTEX.synchronize { SNAPSHOTS[key(card_number, agent_name)] = details }
          end

          def snapshot_for(card_number, agent_name)
            MUTEX.synchronize { SNAPSHOTS[key(card_number, agent_name)] }
          end

          # Called when a Fizzy session ends cleanly. Dispatches a follow-up session if the card
          # was edited since the agent last saw it. Returns true when one was dispatched.
          def redispatch_if_edited(ctx)
            card_number = ctx[:card_number]
            agent_name = ctx[:agent_name]
            before = snapshot_for(card_number, agent_name)
            return false unless before && eligible?(ctx)

            work_item = Summarize.send(:find_work_item, load_work_item_map, card_number)
            return false unless owns_card_work?(work_item, ctx)

            after = Helpers.fetch_card_details(card_number, repo_path: ctx[:project_config]["repo_path"],
                                                            env: Helpers.fizzy_env_for(agent_name || AI_AGENT_NAME))
            return false unless edited?(before, after)
            # A follow-up that started in the meantime will run in this worktree; leave the
            # snapshot alone so the edit is picked up when that session ends.
            return false if session_active?("card-#{card_number}")

            LOG.info "[Fizzy] Card ##{card_number} was edited during #{agent_name}'s session — dispatching follow-up" if defined?(LOG)
            # Only mark the edit as seen once the follow-up is actually running.
            return false unless dispatch_followup(ctx, work_item, before: before, after: after)

            remember(card_number, agent_name, after)
            true
          rescue StandardError => e
            LOG.error "[Fizzy] Card edit check failed for card ##{card_number}: #{e.message}" if defined?(LOG)
            false
          end

          # A failed fetch returns "", which must never count as an edit.
          def edited?(before, after)
            return false if before.to_s.strip.empty? || after.to_s.strip.empty?

            normalize(before) != normalize(after)
          end

          private

          def key(card_number, agent_name)
            "#{card_number}:#{(agent_name || AI_AGENT_NAME).to_s.downcase}"
          end

          def normalize(details)
            details.to_s.gsub(/\s+/, " ").strip
          end

          # Sessions that are themselves a re-dispatch (this check, or the summarize session)
          # never trigger another one, and planning sessions re-read the card every round.
          def eligible?(ctx)
            source_context = ctx[:source_context] || {}
            return false if source_context[:skip_card_edit_check] || source_context[:skip_summarize_redispatch]

            prompt_file = ctx[:prompt_file]
            !(prompt_file && File.exist?(prompt_file) && File.read(prompt_file).include?("## Planning Mode (ACTIVE)"))
          end

          # Only the agent doing the card's work, in the card's worktree, is woken. Reviewers,
          # UAT runs and mention replies from the main checkout are left alone.
          def owns_card_work?(work_item, ctx)
            worktree = work_item&.dig("worktree")
            return false unless worktree && ctx[:chdir] && File.expand_path(worktree) == File.expand_path(ctx[:chdir])

            owner = work_item["agent"]
            owner.nil? || owner.to_s.casecmp?(ctx[:agent_name].to_s)
          end

          # Runs on the card's stored cli_provider/model/effort/profile, like the summarize
          # session, and resumes the agent's own session when the provider allows it.
          def dispatch_followup(ctx, work_item, before:, after:)
            card_number = ctx[:card_number]
            agent_name = ctx[:agent_name]
            project_config = ctx[:project_config]
            overrides = work_item["overrides"] || {}
            worktree = work_item["worktree"]
            title = work_item["title"] || "untitled"
            resume = resume_viable?(project_config: project_config, cli_provider: overrides["cli_provider"],
                                    agent_name: agent_name, chdir: worktree)

            pid, log_file = run_agent(followup_prompt(ctx, title, before, after, resume: resume),
                                      project_config: project_config, chdir: worktree,
                                      log_name: "card-edit-#{card_number}", agent_name: agent_name,
                                      card_number: card_number, source: :fizzy, resume: resume,
                                      cli_provider: overrides["cli_provider"], model: overrides["model"],
                                      explicit_model: overrides["model"] ? true : nil,
                                      effort: overrides["effort"], profile: overrides["profile"],
                                      source_context: { card_number: card_number, dispatched_at: Time.now,
                                                        board_key: ctx[:source_context]&.dig(:board_key),
                                                        skip_card_edit_check: true, skip_summarize_redispatch: true },
                                      skip_column_move: true)
            return nil unless pid

            register_session("card-#{card_number}", pid, log_file: log_file, supersede_key: "card-#{card_number}",
                                                         agent_name: agent_name, title: title)
            pid
          end

          # A resumed session already has the core and channel instructions, so it only gets
          # the notice. A fresh session gets the full prompt around it.
          def followup_prompt(ctx, title, before, after, resume:)
            vars = { "CARD_NUMBER" => ctx[:card_number], "CARD_ID" => ctx[:card_number], "CARD_TITLE" => title,
                     "CARD_BEFORE" => before, "CARD_AFTER" => after }
            if resume
              notice = Prompts::CARD_EDITED.dup
              vars.each { |name, value| notice.gsub!("{{#{name}}}") { value.to_s } }
              return "## Resumed Session — Card Edited\n\n#{notice}"
            end

            render_prompt(Prompts::CARD_EDITED, vars, brain_context: "", agent_name: ctx[:agent_name], channel: :fizzy,
                                                      board_key: Config.board_key_for_project(ctx[:project_config]))
          end
        end
      end
    end
  end
end
