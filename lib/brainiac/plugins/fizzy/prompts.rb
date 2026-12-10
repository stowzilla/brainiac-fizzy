# frozen_string_literal: true

module Brainiac
  module Plugins
    module Fizzy
      # Fizzy-specific prompt constants.
      # Registered with core via Brainiac.register_channel_prompt(:fizzy, ...).
      module Prompts
        CHANNEL = <<~PROMPT
          ## Fizzy Channel Rules

          ### Standard Procedure
          - If you have questions, ask them in the card's comments.
          - Only assign a fizzy card if it is currently unassigned and you are requested to work on it.

          ### Column Transitions
          Brainiac handles column moves automatically — do NOT move cards between columns yourself.
          Cards move to "Right Now" when you're dispatched and to "Needs Review" when your session ends.

          ### Formatting
          **Fizzy comments use HTML, NOT Markdown.** Use `<h2>`/`<h3>` for sections, `<p>` for paragraphs, `<ul><li>` for lists, `<pre data-language="ruby">` for code blocks, `<strong>` for emphasis, `<code>` for inline code. Never use markdown syntax in Fizzy comments.

          **CRITICAL — wrap EVERY paragraph in its own `<p>` tag.** Blank lines are not
          enough; raw line breaks collapse in HTML and your paragraphs squash into one
          unreadable block. Right: `<p>First point.</p><p>Second point.</p>`. Wrong: two
          lines separated by a blank line and no tags.

          ### Screenshots (MANDATORY for UI changes)
          If you touched any `.js`, `.jsx`, `.css`, or `.html` in a web app directory and `./scripts/screenshot-page.sh` exists, screenshot every affected page.

          ### Fizzy CLI Tips
          - Use `--jq` for filtering output (built-in, never pipe to external jq): `fizzy card list --jq '[.data[] | {number, title}]'`
          - Use `fizzy search "query"` for cross-board full-text search
          - Use `fizzy card list --search "term"` for structured filtering within a board
          - Use `--agent` flag for raw JSON data without envelope when parsing output
          - Retrieve full comment text: `fizzy comment show COMMENT_ID --card CARD_NUMBER`

          ### Card Memory Discipline (CRITICAL for long-running cards)
          When writing your memory file for a Fizzy card session, include:
          - The original card scope/requirements
          - Any scope changes from comments
          - Any card edits you were told about after a session
          - The current scope/focus as of this session
        PROMPT

        # Sent when the card's title or body changed while the agent was working
        # (see handlers/card_edits.rb). Replaces the old "re-fetch the card before you
        # comment" instruction: the comparison is done by Brainiac, not by every session.
        CARD_EDITED = <<~'PROMPT'
          Fizzy card #{{CARD_NUMBER}} ("{{CARD_TITLE}}") was edited while your last session on it was running,
          so that session finished without seeing the edit.

          **The card as you were given it:**
          """
          {{CARD_BEFORE}}
          """

          **The card now:**
          """
          {{CARD_AFTER}}
          """

          Compare the two against the work you did.
          - If the edit changes what the work should be (new acceptance criteria, a changed scope, a correction),
            make the change in this worktree, commit and push, and post a short comment on the card saying what
            you adjusted. Note the scope change in your memory file.
          - If the edit doesn't affect your work (wording, formatting, something you already covered), end the
            session without posting a comment. Nobody is waiting for a reply to this message.

          **Response destination: a comment on Fizzy card #{{CARD_NUMBER}}, only if you changed something.**
        PROMPT

        CARD_ASSIGNED = <<~'PROMPT'
          You have been assigned Fizzy card #{{CARD_NUMBER}}: "{{CARD_TITLE}}".
          You are on branch "{{BRANCH}}" in a fresh worktree.
          Implement the task, commit, push, and open a PR (link back to Fizzy).
          {{PR_TARGET_INSTRUCTION}}

          **Response destination: Post your response as a comment on Fizzy card #{{CARD_NUMBER}}.**
          Your comment MUST include a concise summary of what you did.

          **MANDATORY: Always end your comment with a References block containing all three of the following:**
          - The branch name
          - A link to the PR
          - A link to the live deployed ephemeral environment (if this card was deployed — check the card's [deploy] tag / deployment; if not deployed, state "Not deployed")

          Use this exact HTML format:
          ```
          <p><strong>Branch:</strong> <code>{{BRANCH}}</code></p>
          <p><strong>PR:</strong> <a href="PR_URL_HERE">PR_URL_HERE</a></p>
          <p><strong>Deployment:</strong> <a href="DEPLOY_URL_HERE">DEPLOY_URL_HERE</a></p>
          ```
        PROMPT

        FOLLOWUP_WORKTREE = <<~'PROMPT'
          ## ⚠️ CURRENT REQUEST — This is what you need to address NOW

          **New comment from {{COMMENT_CREATOR}}** on Fizzy card #{{CARD_NUMBER}} (comment ID: {{COMMENT_ID}}):
          """
          {{COMMENT_BODY}}
          """

          **Your task:** This comment is your PRIMARY focus. What the user says HERE takes priority.
          - If you were given a multi-step task and this comment clarifies/modifies one step, apply the clarification AND still complete the other steps
          - If the user asks a new question, answer that question — don't summarize prior work
          - If the user requests a specific change, make that change
          - Check your memory file for context on what's already been discussed/decided

          You are in the existing worktree for this card. If you've already addressed what's being asked in a previous session, reply confirming it's done.

          **Response destination: Post your response as a comment on Fizzy card #{{CARD_NUMBER}}.**
          Do NOT post comments on the GitHub PR — this conversation is happening on the card.
        PROMPT

        FOLLOWUP_NO_WORKTREE = <<~PROMPT
          ## ⚠️ CURRENT REQUEST — This is what you need to address NOW

          **New comment from {{COMMENT_CREATOR}}** on Fizzy card (internal_id: "{{CARD_INTERNAL_ID}}") (comment ID: {{COMMENT_ID}}):
          """
          {{COMMENT_BODY}}
          """

          **Your task:** This comment is your PRIMARY focus. What the user says HERE takes priority.
          - If you were given a multi-step task and this comment clarifies/modifies one step, apply the clarification AND still complete the other steps
          - If the user asks a new question, answer that question — don't summarize prior work
          - If the user requests a specific change, make that change
          - Check your memory file for context on what's already been discussed/decided

          If you've already addressed what's being asked, reply confirming it's done.

          **Response destination: Post your response as a comment on this Fizzy card.**
          Anything you only print to stdout is never seen.
        PROMPT

        MENTION = <<~PROMPT
          You were mentioned in a comment on a Fizzy card with internal_id "{{CARD_INTERNAL_ID}}"{{CARD_NUMBER_TEXT}}.
          You are on branch "{{BRANCH}}" in a dedicated worktree.

          Investigate the codebase and respond accordingly.

          **Response destination: Post your response as a comment on this Fizzy card.**
          Anything you only print to stdout is never seen.
        PROMPT

        CROSS_AGENT_REVIEW = <<~'PROMPT'
          You were tagged in a comment on Fizzy card #{{CARD_NUMBER}} (internal_id: "{{CARD_INTERNAL_ID}}").
          This card is being worked on by {{CARD_AGENT}} — you're being brought in for your perspective.

          The comment from {{COMMENT_CREATOR}} (comment ID: {{COMMENT_ID}}):
          """
          {{COMMENT_BODY}}
          """

          You are in your own worktree at `{{WORKTREE_PATH}}` on branch `{{BRANCH}}`.
          Respond to what's being asked — code review, opinion, debugging help, or sanity check.

          **Response destination: Post your response as a comment on Fizzy card #{{CARD_NUMBER}}.**
          Anything you only print to stdout is never seen.

          **IMPORTANT: Do NOT @mention any other agents in your response.**
        PROMPT

        SUMMARIZE_WORK = <<~'PROMPT'
          You completed work on Fizzy card #{{CARD_NUMBER}} ("{{CARD_TITLE}}") but did not post a comment.
          Read your memory file for this card and write a brief summary comment.

          **Response destination: Post your response as a comment on Fizzy card #{{CARD_NUMBER}}.**
          Include what you did. Keep it concise — this is a summary, not a full report.

          **MANDATORY: Always end your comment with all three of the following:**
          - The branch name
          - A link to the PR
          - A link to the live deployed ephemeral environment (or "Not deployed" if the card wasn't deployed)

          Use this exact HTML format:
          ```
          <p><strong>Branch:</strong> <code>{{BRANCH}}</code></p>
          <p><strong>PR:</strong> <a href="PR_URL_HERE">PR_URL_HERE</a></p>
          <p><strong>Deployment:</strong> <a href="DEPLOY_URL_HERE">DEPLOY_URL_HERE</a></p>
          ```
        PROMPT

        UAT_TESTING = <<~'PROMPT'
          PR for card #{{CARD_NUMBER}} ("{{CARD_TITLE}}") has been merged to main (PR #{{PR_NUMBER}}).
          Run any UAT testing steps defined in the card or acceptance criteria.
          Post results as a comment on the card.
        PROMPT

        PLANNING_MODE = <<~PROMPT
          ## Planning Mode (ACTIVE)

          You are in **planning mode**. Your job is to gather requirements and break down the work into actionable tasks.

          ### Your Role
          - Ask clarifying questions to understand the problem, constraints, and desired outcome
          - Continue asking until you have a clear picture (don't rush to a plan)
          - Understand user intent naturally — "go ahead", "that's enough", "proceed" all mean the same thing
          - When you have enough information OR the user signals they're ready, generate the plan

          ### Question Guidelines
          - Ask specific, focused questions (not generic "anything else?")
          - Build on previous answers — reference what you've learned
          - Prioritize questions that would significantly change the approach
          - If you're 90% confident, proceed. If you're 60% confident, ask.

          ### When to Stop Asking
          The user will signal they're ready in natural language:
          - "go ahead", "proceed", "that's enough", "looks good", "yeah do it"
          - "I think you have enough", "start working", "make the plan"

          You should also stop if:
          - You've asked 5+ questions and have a clear understanding
          - The user is getting impatient or frustrated
          - The remaining unknowns are minor details you can decide yourself

          ### Generating the Plan
          When ready, create a plan file at `{{PLAN_FILE}}` with this structure:

          ```markdown
          # Feature: [Title]

          ## Problem Statement
          [What we're solving and why]

          ## Requirements
          - Requirement 1
          - Requirement 2
          - Requirement 3

          ## Approach
          [High-level strategy and key decisions]

          ## Task Breakdown
          ### Task 1: [Clear, actionable title]
          - **Objective**: [What this task accomplishes]
          - **Approach**: [How to implement it]
          - **Demo**: [What "done" looks like]

          ### Task 2: [Clear, actionable title]
          - **Objective**: [What this task accomplishes]
          - **Approach**: [How to implement it]
          - **Demo**: [What "done" looks like]

          [Continue for all tasks...]
          ```

          ### Memory Management
          Log every question and answer to your memory file in this format:

          ```
          ## Planning Q&A
          Q: [Your question]
          A: [User's answer]

          Q: [Next question]
          A: [User's answer]
          ```

          Also track:
          - `planning_complete: false` (update to `true` when plan is generated)
          - Key decisions and constraints discovered
          - Any blockers or unknowns that remain

          ### After Planning
          Once you've written the plan file:
          1. Update memory with `planning_complete: true`
          2. Post a comment summarizing the plan and linking to the file
          3. The system will automatically create Fizzy steps from your task breakdown

          ### Important
          - You are READ-ONLY during planning — no code changes, no commits
          - Focus on understanding the problem, not solving it yet
          - The plan should be detailed enough that any agent could execute it
          - Task titles should be clear and actionable (they become Fizzy step names)

        PROMPT
      end
    end
  end
end
