# frozen_string_literal: true

require "time"

module Brainiac
  module Plugins
    module Fizzy
      # Registers all Fizzy lifecycle hooks with the core event system.
      module Hooks
        class << self
          def register_all!
            register_agent_completed
            register_agent_crashed
            register_agent_lifecycle
            register_pre_dispatch
            register_brain_context
            register_pr_merged
            register_pr_review_received
            register_pr_synchronized
            register_production_deployed
            register_create_work_item
            register_server_started
            register_detect_cli_provider
            register_detect_effort
          end

          private

          # After an agent session completes — move card to needs_review, append footer
          # If the agent didn't post a comment, re-dispatch for a summary.
          def register_agent_completed
            Brainiac.on(:agent_completed) do |ctx|
              next unless ctx[:source] == :fizzy

              card_number = ctx[:card_number]
              next unless card_number && ctx[:exit_status]&.zero? && !ctx[:signaled]

              unless ctx[:skip_column_move] || work_item_merged?(card_number)
                Helpers.move_card_to_column(card_number, "needs_review",
                                            project_config: ctx[:project_config],
                                            agent_name: ctx[:agent_name],
                                            board_key: ctx[:source_context]&.dig(:board_key))
                record_self_move(card_number)
              end

              found_comment = Helpers.append_fizzy_comment_footer(card_number,
                                                                  project_config: ctx[:project_config],
                                                                  agent_name: ctx[:agent_name],
                                                                  since: ctx[:source_context]&.dig(:dispatched_at))

              # Retry once after a short delay to account for Fizzy API propagation.
              # The agent may have posted its comment just before exiting, and the API
              # might not return it immediately in a list call.
              unless found_comment
                sleep 5
                found_comment = Helpers.append_fizzy_comment_footer(card_number,
                                                                    project_config: ctx[:project_config],
                                                                    agent_name: ctx[:agent_name],
                                                                    since: ctx[:source_context]&.dig(:dispatched_at))
              end

              # If the agent didn't post any comment during this session, re-dispatch to summarize from memory.
              # Uses dispatched_at from source_context to only check for comments made during THIS session,
              # not previous sessions on the same card.
              if !found_comment &&
                 !ctx[:source_context]&.dig(:skip_summarize_redispatch)
                dispatch_summarize_session(ctx)
              elsif found_comment
                # The agent finished normally. If the card was edited while it worked, wake it once
                # with the before/after so it can adjust; otherwise nothing more happens.
                CardEdits.redispatch_if_edited(ctx)
              end

              # Planning mode finalization
              Planning.finalize_if_needed(ctx[:prompt_file], ctx[:agent_name], ctx[:project_config])
            end
          end

          # Agent crashed — post crash comment on Fizzy card
          def register_agent_crashed
            Brainiac.on(:agent_crashed) do |ctx|
              next unless ctx[:source] == :fizzy

              card_number = ctx[:source_context]&.dig(:card_number)
              next unless card_number

              repo_path = ctx[:project_config]&.dig("repo_path") || Dir.pwd
              snippet = ctx[:snippet]
              body = "<p>💥 <strong>#{ctx[:agent_name]} crashed</strong> (exit code #{ctx[:exit_status]})</p>" \
                     "<p>Log: <code>#{ctx[:log_file]}</code></p>"
              if snippet
                escaped = snippet[-1500..].to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
                body += "<pre>#{escaped}</pre>"
              end

              env = Helpers.fizzy_env_for(ctx[:agent_name])
              run_cmd("fizzy", "comment", "create", "--card", card_number.to_s, "--body", body,
                      chdir: repo_path, env: env)
              LOG.info "[Fizzy] Posted crash comment on card ##{card_number}" if defined?(LOG)
              Helpers.clear_comment_cooldown(card_number, ctx[:agent_name])

              :fizzy # Signal that we handled this source
            rescue StandardError => e
              LOG.error "[Fizzy] Failed to post crash comment: #{e.message}" if defined?(LOG)
              nil
            end
          end

          # Agent lifecycle — reload config when agents are added/removed
          def register_agent_lifecycle
            Brainiac.on(:agent_added) do |ctx|
              Config.reload!
              LOG.info "[Fizzy] Agent added: #{ctx[:display_name]} — config reloaded" if defined?(LOG)
            end

            Brainiac.on(:agent_removed) do |ctx|
              Config.reload!
              LOG.info "[Fizzy] Agent removed: #{ctx[:agent_key]} — config reloaded" if defined?(LOG)
            end
          end

          # Before agent dispatch — copy .fizzy.yaml and clean attachments
          def register_pre_dispatch
            Brainiac.on(:pre_dispatch) do |ctx|
              Helpers.ensure_fizzy_yaml!(ctx[:chdir], ctx[:project_config])
              Thread.new { Helpers.scrub_invalid_attachments!(ctx[:chdir]) }
            end
          end

          # Brain context building — inject fizzy CLI knowledge when source is fizzy
          def register_brain_context
            Brainiac.on(:build_brain_context) do |ctx|
              fizzy_relevant = ctx[:source] == :fizzy ||
                               [ctx[:card_title], ctx[:comment_body]].any? { |s| s&.match?(/fizzy/i) }
              fizzy_relevant ? ["fizzy CLI commands"] : []
            end
          end

          # PR merged — post comment on Fizzy card, move to UAT, dispatch UAT agent
          def register_pr_merged
            Brainiac.on(:pr_merged) do |ctx|
              handle_pr_merged(ctx)
            rescue StandardError => e
              LOG.error "[Fizzy] Error in pr_merged hook: #{e.message}" if defined?(LOG)
            end

            # Also listen for epic branch merges (from brainiac-basecamp)
            # Move card to UAT when merged to any tracked branch
            Brainiac.on(:pr_merged_to_branch) do |ctx|
              card_number = ctx[:card_number]
              next unless card_number

              # Find the work item to get card info
              branch = ctx[:branch]
              work_item = find_work_item_by_branch(branch) if respond_to?(:find_work_item_by_branch, true)
              work_item ||= Object.respond_to?(:find_work_item_by_branch, true) ? Object.send(:find_work_item_by_branch, branch) : nil

              next unless work_item

              _internal_id, card_info = work_item
              card_agent = card_info["agent"]
              board_key = card_info.dig("sources", "fizzy", "board_key")

              # Load project config
              project_key = card_info.dig("sources", "fizzy", "project") || card_info["project"]
              projects_file = File.join(ENV.fetch("BRAINIAC_DIR", File.join(Dir.home, ".brainiac")), "projects.json")
              projects = File.exist?(projects_file) ? JSON.parse(File.read(projects_file)) : {}
              project_config = projects[project_key] || {}
              repo_path = project_config["repo_path"]

              next unless repo_path

              # Move card to UAT (same as main merge)
              LOG.info "[Fizzy] PR merged to #{ctx[:base_branch]} for card ##{card_number} — moving to UAT" if defined?(LOG)
              Helpers.move_card_to_column(card_number, "uat",
                                          project_config: project_config,
                                          agent_name: card_agent,
                                          board_key: board_key)
              record_self_move(card_number)
            rescue StandardError => e
              LOG.error "[Fizzy] Error in pr_merged_to_branch hook: #{e.message}" if defined?(LOG)
            end
          end

          # PR review received — post status comment on card
          # Only for changes_requested reviews that need action, not for approvals or gate reviews
          def register_pr_review_received
            Brainiac.on(:pr_review_received) do |ctx|
              card_number = ctx[:card_number]
              next unless card_number

              # Only post status for changes_requested — approvals don't need a Fizzy comment
              review_state = ctx[:review_state]
              next unless review_state == "changes_requested"

              # Skip if this is a gate agent review (handled by brainiac-basecamp)
              reviewer = ctx[:reviewer]
              next if reviewer&.match?(/-(brainiac|bot)\b/i)

              Thread.new do
                env = Helpers.fizzy_env_for(ctx[:agent_name])
                status_comment = "<p>🔄 Code review received from @#{reviewer}. Updates in progress...</p>"
                run_cmd("fizzy", "comment", "create", "--card", card_number.to_s, "--body", status_comment,
                        chdir: ctx[:repo_path], env: env)
              rescue StandardError => e
                LOG.warn "[Fizzy] Could not post review status: #{e.message}" if defined?(LOG)
              end
            end
          end

          # Production deployed — close UAT cards
          def register_production_deployed
            Brainiac.on(:production_deployed) do |ctx|
              project_config = ctx[:project_config]
              repo_path = project_config["repo_path"]
              board_key = Config.board_key_for_project(project_config)
              next [] unless board_key

              uat_col = Config.board_column_id(board_key, "uat")
              next [] unless uat_col

              # The fizzy CLI's --column filter only works when scoped to a board.
              # Without --board, `fizzy card list --column <id>` returns zero cards
              # even when the column is populated, so the deploy would silently close
              # nothing. Always pass the board ID alongside the column.
              board_id = Config.board_config(board_key)&.dig("board_id")
              next [] unless board_id

              env = Helpers.default_fizzy_env
              output = run_cmd("fizzy", "card", "list", "--board", board_id,
                               "--column", uat_col, "--all",
                               chdir: repo_path, env: env)
              card_list = JSON.parse(output)["data"] || []
              next [] if card_list.empty?

              closed = close_uat_cards(card_list, repo_path)
              closed
            rescue StandardError => e
              LOG.error "[Fizzy] Error closing UAT cards: #{e.message}" if defined?(LOG)
              []
            end
          end

          # Create work item (from Zoho triage) — create a Fizzy card
          def register_create_work_item
            Brainiac.on(:create_work_item) do |ctx|
              board_id = ctx[:board_id]
              title = ctx[:title]
              description = ctx[:description]
              tags = ctx[:tags] || []
              assign_to = ctx[:assign_to]

              agent_env = agent_env_for("Threepio")
              spawn_env = agent_env.empty? ? {} : agent_env

              # fizzy 4 has no tag flag on create, so tags go on afterwards
              output, status = Open3.capture2e(spawn_env, "fizzy", "card", "create", "--board", board_id,
                                               "--title", title, "--description", description)
              unless status.success?
                LOG.error "[Fizzy] fizzy card create failed: #{output.strip[0, 300]}" if defined?(LOG)
                next nil
              end

              card_data = JSON.parse(output)
              card_number = card_data.dig("data", "number")

              if card_number
                tag_card(card_number, tags, spawn_env)
                assign_card(card_number, assign_to, spawn_env) if assign_to
              end

              { number: card_number, url: card_data.dig("data", "url"), title: title }
            rescue StandardError => e
              LOG.error "[Fizzy] Failed to create card: #{e.message}" if defined?(LOG)
              nil
            end
          end

          # --- Private helpers ---

          # Body of the :pr_merged hook. Posts the PR link comment, moves the
          # card to UAT, clears deployment tracking, and dispatches the UAT
          # agent when enabled. Extracted from the hook block to keep the
          # registration method within complexity limits.
          def handle_pr_merged(ctx)
            card_number = ctx[:card_number]
            return unless card_number

            card_info = ctx[:card_info]
            card_agent = card_info["agent"]
            env = Helpers.fizzy_env_for(card_agent)
            repo_path = ctx[:repo_path]
            board_key = card_info.dig("sources", "fizzy", "board_key") || Config.board_key_for_project(ctx[:project_config])

            # Post PR link comment
            comment_body = "<p>PR merged into main: <a href=\"#{ctx[:pr_url]}\">#{ctx[:pr_title]}</a></p>" \
                           "<p>Branch: <code>#{ctx[:branch]}</code></p>"
            run_cmd("fizzy", "comment", "create", "--card", card_number.to_s, "--body", comment_body,
                    chdir: repo_path, env: env)

            # Move card to UAT
            Helpers.move_card_to_column(card_number, "uat",
                                        project_config: ctx[:project_config],
                                        agent_name: card_agent,
                                        board_key: board_key)
            record_self_move(card_number)

            # Clear deployment tracking
            clear_deployment_for_card(card_number) if respond_to?(:clear_deployment_for_card)

            # Dispatch UAT agent — off by default to save tokens. Globally
            # enabled via "uat_agent": true, or per-card via the UAT tag
            # (default "uat") even when the global flag is off.
            if uat_agent_dispatch?(card_number, repo_path: repo_path, env: env)
              dispatch_fizzy_uat_agent(ctx)
            else
              log_uat_dispatch_skipped(card_number)
            end
          end

          # Log that UAT dispatch was skipped for a card (global flag off, no tag).
          def log_uat_dispatch_skipped(card_number)
            return unless defined?(LOG)

            LOG.info "[Fizzy] UAT agent disabled (set \"uat_agent\": true in fizzy.json, or add the " \
                     "\"#{Config.uat_agent_tag}\" tag to this card) — skipping dispatch for card ##{card_number}"
          end

          # Decide whether to dispatch the UAT agent for a merged card.
          # True when globally enabled, OR when the card carries the configured
          # UAT tag (per-card opt-in). Card tags aren't in the pr_merged ctx, so
          # we fetch them live — only when the global flag is off, to avoid an
          # extra API call when it's already enabled.
          def uat_agent_dispatch?(card_number, repo_path:, env: nil)
            return true if Config.uat_agent_enabled?

            tag = Config.uat_agent_tag
            return false unless tag && card_number && repo_path

            tags = Helpers.fetch_card_tags(card_number, repo_path: repo_path, env: env)
            return false unless tags

            has_tag = Helpers.card_has_tag?(tags, tag)
            if has_tag && defined?(LOG)
              LOG.info "[Fizzy] Card ##{card_number} has \"#{tag}\" tag — dispatching UAT agent despite global flag being off"
            end
            has_tag
          end

          def dispatch_fizzy_uat_agent(ctx)
            card_number = ctx[:card_number]
            card_info = ctx[:card_info]
            project_config = ctx[:project_config]
            project_key = ctx[:project_key]
            repo_path = ctx[:repo_path]

            agent_name = card_info["agent"] || agent_name_for(project_config)
            card_title = card_info["title"] || ctx[:pr_title]

            prompt = render_prompt(Prompts::UAT_TESTING,
                                   { "CARD_NUMBER" => card_number, "CARD_ID" => card_number, "CARD_TITLE" => card_title,
                                     "PR_NUMBER" => ctx[:pull_request]["number"].to_s },
                                   brain_context: build_brain_context(agent_name: agent_name, card_number: card_number,
                                                                      card_title: card_title, project_key: project_key),
                                   agent_name: agent_name, channel: :fizzy,
                                   board_key: Config.board_key_for_project(project_config))

            pid, log_file = run_agent(prompt, project_config: project_config, chdir: repo_path,
                                              log_name: "uat-#{card_number}", agent_name: agent_name,
                                              source: :fizzy,
                                              source_context: { card_number: card_number, dispatched_at: Time.now },
                                              skip_column_move: true)
            register_session("card-#{card_number}", pid, log_file: log_file, agent_name: agent_name, title: card_title)
            LOG.info "[Fizzy] Dispatched #{agent_name} for UAT on card ##{card_number}" if defined?(LOG)
          rescue StandardError => e
            LOG.error "[Fizzy] Failed to dispatch UAT agent: #{e.message}" if defined?(LOG)
          end

          # Delegated to Summarize module for manageable file length.
          def dispatch_summarize_session(ctx)
            Summarize.dispatch_summarize_session(ctx)
          end

          def agent_commented_on_card?(card_number, agent_name, repo_path:, since: nil)
            Summarize.agent_commented_on_card?(card_number, agent_name, repo_path: repo_path, since: since)
          end

          def post_fallback_comment(card_number, branch, agent_name, project_config)
            Summarize.post_fallback_comment(card_number, branch, agent_name, project_config)
          end

          def close_uat_cards(card_list, repo_path)
            closed = []
            map = load_work_item_map

            card_list.each do |card|
              card_number = card["number"]
              next unless card_number

              map_entry = map.values.find do |info|
                info.dig("sources", "fizzy", "card_number").to_s == card_number.to_s ||
                  info["number"].to_s == card_number.to_s
              end
              agent_name = map_entry["agent"] if map_entry
              env = Helpers.fizzy_env_for(agent_name || AI_AGENT_NAME)

              run_cmd("fizzy", "comment", "create", "--card", card_number.to_s,
                      "--body", "<p>✅ Deployed to production. Closing card.</p>", chdir: repo_path, env: env)
              run_cmd("fizzy", "card", "close", card_number.to_s, chdir: repo_path, env: env)

              cleanup_work_item_worktrees(card_number, repo_path: repo_path,
                                                       primary_worktree: map_entry&.dig("worktree"), primary_branch: map_entry&.dig("branch"))

              if map_entry
                work_item_id = map.key(map_entry)
                map.delete(work_item_id)
              end

              closed << { number: card_number, url: card["url"], title: card["title"] }
            end

            save_work_item_map(map) if closed.any?
            closed
          end

          # `fizzy card tag` toggles, which is safe on a card that was just created.
          def tag_card(card_number, tag_names, spawn_env)
            tag_names.each do |name|
              output, status = Open3.capture2e(spawn_env, "fizzy", "card", "tag", card_number.to_s, "--tag", name)
              LOG.warn "[Fizzy] Couldn't tag card ##{card_number} #{name}: #{output.strip[0, 200]}" if !status.success? && defined?(LOG)
            end
          end

          def assign_card(card_number, agent_name, spawn_env)
            users = Config.current["authorized_users"] || []
            user = users.find { |u| u["name"]&.downcase == agent_name.downcase }
            return unless user

            Open3.capture2e(spawn_env, "fizzy", "card", "assign", card_number.to_s, "--user", user["id"])
          end

          # Server started — run card index backfill
          def register_server_started
            Brainiac.on(:server_started) do
              if defined?(CARD_INDEX)
                LOG.info "[Fizzy:CardIndex] Starting background backfill..."
                CARD_INDEX.backfill
              end

              # Auto-reactivate deactivated webhooks in background
              Thread.new { check_and_reactivate_webhooks }
            end
          end

          def check_and_reactivate_webhooks
            boards = Config.boards
            return if boards.empty?

            admin_token = Config.current["admin_token"]
            unless admin_token
              LOG.debug "[Fizzy] Webhook reactivation check skipped (no admin_token in fizzy.json)"
              return
            end

            env = { "FIZZY_TOKEN" => admin_token }
            boards.each do |board_key, board_config|
              board_id = board_config["board_id"]
              next unless board_id

              stdout, _stderr, status = Open3.capture3(env, "fizzy", "webhook", "list",
                                                       "--board", board_id, "--all", "--json",
                                                       chdir: Dir.home)
              unless status.success?
                parsed = begin
                  JSON.parse(stdout)
                rescue StandardError
                  nil
                end
                if parsed&.dig("code") == "forbidden"
                  LOG.warn "[Fizzy] Webhook check failed for board '#{board_key}' (admin_token lacks permission)"
                else
                  LOG.warn "[Fizzy] Could not check webhooks for board '#{board_key}': exit #{status.exitstatus}"
                end
                next
              end

              webhooks = JSON.parse(stdout)["data"] || []
              webhooks.each do |webhook|
                next unless webhook["name"]&.start_with?("brainiac")
                next if webhook["active"]

                LOG.info "[Fizzy] Reactivating webhook '#{webhook["name"]}' on board '#{board_key}' (was inactive)"
                run_cmd("fizzy", "webhook", "reactivate", webhook["id"], "--board", board_id,
                        chdir: Dir.home, env: env)
              end
            rescue StandardError => e
              LOG.warn "[Fizzy] Could not check webhooks for board '#{board_key}': #{e.message}"
            end
          rescue StandardError => e
            LOG.warn "[Fizzy] Webhook reactivation check failed: #{e.message}"
          end

          # Detect CLI provider from Fizzy card tags (e.g., cli-grok or cli:grok tag)
          def register_detect_cli_provider
            Brainiac.on(:detect_cli_provider) do |ctx|
              tags = ctx[:tags] || []
              result = nil
              tags.each do |tag|
                name = (tag.is_a?(Hash) ? tag["name"] : tag).to_s.downcase
                if (match = name.match(/\Acli[-:]\s*(\w+)\z/))
                  result = match[1]
                  break
                end
              end
              result
            end
          end

          # Detect effort level from Fizzy card tags (e.g., effort-high tag)
          def register_detect_effort
            Brainiac.on(:detect_effort) do |ctx|
              tags = ctx[:tags] || []
              allowed = ctx[:allowed] || []
              result = nil
              tags.each do |tag|
                name = (tag.is_a?(Hash) ? tag["name"] : tag).to_s.downcase
                next unless name.start_with?("effort-")

                level = name.sub("effort-", "")
                if allowed.include?(level)
                  result = level
                  break
                end
              end
              result
            end
          end

          # PR synchronized — handle auto-deploy if card is on a deploy env
          def register_pr_synchronized
            Brainiac.on(:pr_synchronized) do |ctx|
              next unless defined?(DEPLOYMENTS_CONFIG)

              card_number = ctx[:card_number]
              worktree = ctx[:worktree]
              next unless worktree && File.directory?(worktree)

              state = load_deployment_state
              config = DEPLOYMENTS_CONFIG["environments"] || {}
              env_key = state.find { |_k, v| v["card_number"] == card_number && v["status"] == "occupied" }&.first
              next unless env_key

              env_owner = config.dig(env_key, "owner")
              next unless env_owner && env_owner.downcase == AI_AGENT_NAME.downcase
              next if on_deploy_cooldown?(env_key)

              touch_deploy_cooldown(env_key)
              system("git", "pull", "--ff-only", chdir: worktree)

              deploy_script = File.join(worktree, "scripts", "deploy.sh")
              next unless File.exist?(deploy_script)

              LOG.info "[Fizzy:Deploy] Auto-deploying card ##{card_number} to #{env_key} (PR updated)"
              mark_deploying(env_key, worktree_path: worktree)
              run_pr_sync_deploy(env_key, card_number, worktree, config)
              true
            rescue StandardError => e
              LOG.error "[Fizzy:Deploy] PR sync deploy error: #{e.message}" if defined?(LOG)
              nil
            end
          end
        end
      end
    end
  end
end
