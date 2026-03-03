#!/usr/bin/env bash
# =============================================================================
# RALPH HARNESS v4
# bash 3+ compatible (macOS default shell)
#
# Architecture: .ralph/ always lives inside the git repo (REPO_DIR/.ralph)
#   Both --repo and standalone modes use the same unified layout.
#   Lock files are committed to git so all agents share coordination state.
#   Runtime scratch (workspaces/, logs/, costs) is gitignored.
#
# Default agents: OSRS slayer masters + Zezima
#   WiseOldMan, Duradel, Zezima, Vannaka, Nieve, Krystilia, Chaeldar, Turael, Mazchna, Konar
#
# Usage:
#   ./ralph-harness.sh init "Build a URL shortener in FastAPI"
#   ./ralph-harness.sh init --repo ~/my-project "Add JWT auth"
#   ./ralph-harness.sh plan
#   ./ralph-harness.sh task-review
#   ./ralph-harness.sh run --agents 4
#   ./ralph-harness.sh dashboard
#   ./ralph-harness.sh done --pr
# =============================================================================

set -euo pipefail

# ─── Defaults ────────────────────────────────────────────────────────────────
DEFAULT_AGENTS="WiseOldMan,Duradel,Zezima,Vannaka,Nieve,Krystilia,Chaeldar,Turael,Mazchna,Konar"
RALPH_AGENTS="${RALPH_AGENTS:-$DEFAULT_AGENTS}"

MODEL_PRIMARY="${CLAUDE_MODEL:-sonnet}"
MODEL_FALLBACK="${CLAUDE_FALLBACK:-haiku}"
STALE_LOCK_MINUTES="${RALPH_STALE_MINUTES:-30}"

# Verbosity: 0=tool names only (default), 1=+tool inputs, 2=+tool outputs+reasoning
RALPH_VERBOSE="${RALPH_VERBOSE:-0}"

NC=$'\033[0m'
BOLD=$'\033[1m'
DIM=$'\033[2m'

# ─── Resolve config (set after init loads state) ─────────────────────────────
# These are set by load_config after init has run
RALPH_DIR=""
REPO_DIR=""
RALPH_BRANCH=""
TASKS_FILE=""
CURRENT_TASKS_DIR=""
COMPLETED_TASKS_DIR=""
FAILED_TASKS_DIR=""
TASK_ROOT=""   # root of the git repo — task lock files live here, not in RALPH_DIR
WORKSPACES_DIR=""
LOGS_DIR=""
PIDS_FILE=""
COST_FILE=""

load_config() {
  # Find the nearest .ralph dir: in a --repo path or the default
  local state_file="${RALPH_STATE:-}"

  # If RALPH_STATE is set explicitly, use it
  if [[ -z "$state_file" ]]; then
    # Look for .ralph/state in cwd and parents, then fall back to ~/.ralph
    local dir="$PWD"
    while [[ "$dir" != "/" ]]; do
      if [[ -f "${dir}/.ralph/state" ]]; then
        state_file="${dir}/.ralph/state"
        break
      fi
      dir="$(dirname "$dir")"
    done
    # Fall back to home
    if [[ -z "$state_file" && -f "${HOME}/.ralph/state" ]]; then
      state_file="${HOME}/.ralph/state"
    fi
  fi

  # Also check the canonical standalone location as a final fallback
  if [[ -z "$state_file" && -f "${HOME}/.ralph/upstream/.ralph/state" ]]; then
    state_file="${HOME}/.ralph/upstream/.ralph/state"
  fi

  if [[ -f "$state_file" ]]; then
    # shellcheck disable=SC1090
    source "$state_file"
  fi

  # Unified model: RALPH_DIR is always REPO_DIR/.ralph
  # TASK_ROOT is always RALPH_DIR — no special casing needed.
  # Lock files live inside .ralph/ which is inside the git repo → agents can commit them.
  TASK_ROOT="${RALPH_DIR}"

  TASKS_FILE="${RALPH_DIR}/TASKS.md"
  CURRENT_TASKS_DIR="${RALPH_DIR}/current_tasks"
  COMPLETED_TASKS_DIR="${RALPH_DIR}/completed_tasks"
  FAILED_TASKS_DIR="${RALPH_DIR}/failed_tasks"
  WORKSPACES_DIR="${RALPH_DIR}/workspaces"
  LOGS_DIR="${RALPH_DIR}/logs"
  PIDS_FILE="${RALPH_DIR}/pids"
  COST_FILE="${RALPH_DIR}/costs.ndjson"
}

save_config() {
  mkdir -p "$RALPH_DIR"
  cat > "${RALPH_DIR}/state" << EOF
RALPH_DIR="${RALPH_DIR}"
REPO_DIR="${REPO_DIR}"
RALPH_BRANCH="${RALPH_BRANCH}"
RALPH_AGENTS="${RALPH_AGENTS}"
MODEL_PRIMARY="${MODEL_PRIMARY}"
MODEL_FALLBACK="${MODEL_FALLBACK}"
TASK_ROOT="${TASK_ROOT}"
EOF
}

# ─── Color + role lookup (case-based, bash 3 compatible) ─────────────────────
agent_color() {
  case "$1" in
    WiseOldMan)  printf '\033[38;5;220m' ;;  # gold — wise sage
    Duradel)     printf '\033[38;5;196m' ;;  # red — fearsome slayer master
    Zezima)      printf '\033[38;5;51m'  ;;  # cyan — legendary #1
    Vannaka)     printf '\033[38;5;82m'  ;;  # green — jungle slayer master
    Nieve)       printf '\033[38;5;213m' ;;  # pink — gnome stronghold master
    Krystilia)   printf '\033[38;5;208m' ;;  # orange — wilderness slayer
    Chaeldar)    printf '\033[38;5;147m' ;;  # lavender — fairy realm master
    Turael)      printf '\033[38;5;250m' ;;  # light grey — easiest master
    Mazchna)     printf '\033[38;5;240m' ;;  # dark grey — slayer dungeon
    Konar)       printf '\033[38;5;33m'  ;;  # blue — mount karuulm master
    # Any custom name cycles through a palette by first char
    [A-Ea-e]*)   printf '\033[38;5;75m'  ;;
    [F-Jf-j]*)   printf '\033[38;5;150m' ;;
    [K-Ok-o]*)   printf '\033[38;5;220m' ;;
    [P-Tp-t]*)   printf '\033[38;5;204m' ;;
    *)           printf '\033[38;5;252m' ;;
  esac
}

agent_role() {
  case "$1" in
    WiseOldMan)  echo "You specialize in architecture decisions, code review, and ensuring the overall design is sound. You question assumptions and spot problems others miss." ;;
    Duradel)     echo "You specialize in the hardest, most complex tasks. Core feature implementation, tricky algorithms, and anything requiring deep technical skill." ;;
    Zezima)      echo "You are a generalist of legendary skill. You pick up whatever task is most critical and execute it with precision." ;;
    Vannaka)     echo "You specialize in build systems, CI/CD pipelines, Docker, and DevOps tooling." ;;
    Nieve)       echo "You specialize in writing comprehensive tests — unit, integration, and end-to-end." ;;
    Krystilia)   echo "You specialize in security, authentication flows, input validation, and hardening." ;;
    Chaeldar)    echo "You specialize in API design, documentation, and developer experience." ;;
    Turael)      echo "You specialize in scaffolding, boilerplate, config files, and project structure." ;;
    Mazchna)     echo "You specialize in database schema design, migrations, and query optimization." ;;
    Konar)       echo "You specialize in performance profiling, optimization, and eliminating bottlenecks." ;;
    *)           echo "You are a general-purpose coding agent." ;;
  esac
}

# ─── Logging ─────────────────────────────────────────────────────────────────
log() {
  local agent="${1:-HARNESS}"
  local msg="$2"
  local color
  color=$(agent_color "$agent")
  local ts
  ts=$(date '+%H:%M:%S')
  printf "${DIM}[%s]${NC} ${BOLD}${color}[⚔ %-13s]${NC} %s\n" "$ts" "$agent" "$msg"
  if [[ -n "$LOGS_DIR" ]]; then
    mkdir -p "$LOGS_DIR"
    printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$agent" "$msg" \
      >> "${LOGS_DIR}/${agent}.log" 2>/dev/null || true
  fi
}

die() { printf '\033[31mERROR: %s\033[0m\n' "$1" >&2; exit 1; }

# ─── Cost tracking ───────────────────────────────────────────────────────────
track_cost() {
  local agent="$1" cost="$2" session="$3"
  [[ -z "$COST_FILE" ]] && return
  mkdir -p "$(dirname "$COST_FILE")"
  printf '{"agent":"%s","session":%s,"cost":%s,"ts":"%s"}\n' \
    "$agent" "$session" "$cost" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    >> "$COST_FILE" 2>/dev/null || true
}

total_cost() {
  [[ -f "$COST_FILE" ]] || { echo "0.00"; return; }
  jq -s '[.[].cost] | add // 0 | (. * 100 | round) / 100' "$COST_FILE" 2>/dev/null || echo "0.00"
}

check_budget() {
  local budget="${RALPH_BUDGET:-0}"
  [[ "$budget" == "0" ]] && return 0
  local spent
  spent=$(total_cost)
  # Use python3 for float comparison (bash 3 has no float arithmetic)
  python3 -c "import sys; sys.exit(0 if float('${spent}') < float('${budget}') else 1)" 2>/dev/null
}

# ─── Task file helpers ───────────────────────────────────────────────────────
# TASKS.md format:
#   ## task_name
#   depends: other_task, another_task   (optional — omit line if no deps)
#   Description of the task.
#   (blank line)
#
# Lock files: CURRENT_TASKS_DIR/task_name.lock  (contains agent name)
# Done files: COMPLETED_TASKS_DIR/task_name.lock
# Failed:     FAILED_TASKS_DIR/task_name.lock

tasks_list_all() {
  # Returns all task names defined in TASKS.md
  grep "^## " "$TASKS_FILE" 2>/dev/null | sed 's/^## //' | tr -d ' '
}

task_dependencies() {
  # Returns space-separated dependency names for a given task (empty if none)
  local task_name="$1"
  awk "/^## ${task_name}$/{found=1; next}
       found && /^depends:/{gsub(/depends:[ \t]*/,\"\"); gsub(/,[ \t]*/,\" \"); print; exit}
       found && /^## /{exit}" \
    "$TASKS_FILE" 2>/dev/null | tr -d ' '
}

task_deps_satisfied() {
  # Returns 0 (true) if all dependencies of a task are in completed_tasks/
  local task_name="$1"
  local deps
  deps=$(task_dependencies "$task_name")
  [[ -z "$deps" ]] && return 0  # no deps → always satisfied
  local dep
  for dep in $deps; do
    [[ -f "${COMPLETED_TASKS_DIR}/${dep}.lock" ]] || return 1
  done
  return 0
}

tasks_list_pending() {
  # Tasks with no lock file AND all dependencies satisfied
  local task
  for task in $(tasks_list_all); do
    if [[ ! -f "${CURRENT_TASKS_DIR}/${task}.lock" ]] && \
       [[ ! -f "${COMPLETED_TASKS_DIR}/${task}.lock" ]] && \
       [[ ! -f "${FAILED_TASKS_DIR}/${task}.lock" ]]; then
      if task_deps_satisfied "$task"; then
        echo "$task"
      fi
    fi
  done
}

tasks_list_blocked() {
  # Tasks whose dependencies are not yet complete
  local task
  for task in $(tasks_list_all); do
    if [[ ! -f "${CURRENT_TASKS_DIR}/${task}.lock" ]] && \
       [[ ! -f "${COMPLETED_TASKS_DIR}/${task}.lock" ]] && \
       [[ ! -f "${FAILED_TASKS_DIR}/${task}.lock" ]]; then
      if ! task_deps_satisfied "$task"; then
        echo "$task"
      fi
    fi
  done
}

tasks_all_complete() {
  # Returns 0 (true) if every task has a completed lock
  local total done_count
  total=$(tasks_list_all | wc -l | tr -d ' ') || total=0
  done_count=$(ls "${COMPLETED_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || done_count=0
  [[ "$total" -gt 0 && "$done_count" -ge "$total" ]]
}

task_description() {
  local task_name="$1"
  # Extract lines after ## heading, skipping the depends: line
  awk "/^## ${task_name}$/{found=1; next}
       found && /^depends:/{next}
       found && /^## /{exit}
       found && NF{print}" \
    "$TASKS_FILE" 2>/dev/null | head -5 | tr '\n' ' '
}

# Stale lock: if a lock file is older than STALE_LOCK_MINUTES, release it
release_stale_locks() {
  [[ ! -d "$CURRENT_TASKS_DIR" ]] && return
  local lock
  for lock in "${CURRENT_TASKS_DIR}"/*.lock; do
    [[ -f "$lock" ]] || continue
    local age_minutes
    # macOS stat uses -f %m for mtime, Linux uses -c %Y
    local mtime
    mtime=$(stat -f %m "$lock" 2>/dev/null || stat -c %Y "$lock" 2>/dev/null) || continue
    local now
    now=$(date +%s)
    age_minutes=$(( (now - mtime) / 60 ))
    if [[ $age_minutes -gt $STALE_LOCK_MINUTES ]]; then
      local agent
      agent=$(cat "$lock" 2>/dev/null) || agent="unknown"
      log "HARNESS" "⚠ Stale lock released: $(basename "$lock") was held by $agent for ${age_minutes}m"
      mv "$lock" "${FAILED_TASKS_DIR}/$(basename "$lock").stale" 2>/dev/null || rm -f "$lock"
    fi
  done
}

# ─── Init ─────────────────────────────────────────────────────────────────────
cmd_init() {
  local goal="" repo="" branch="" agents_arg=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --repo)    repo="$2";    shift 2 ;;
      --branch)  branch="$2";  shift 2 ;;
      --agents)  agents_arg="$2"; shift 2 ;;
      --budget)  export RALPH_BUDGET="$2"; shift 2 ;;
      -*)        die "Unknown flag: $1" ;;
      *)         goal="$1";    shift ;;
    esac
  done

  [[ -z "$goal" ]] && die "Usage: $0 init [--repo /path] [--branch name] [--agents \"A,B,C\"] \"<goal>\""

  # Set agent names if provided
  [[ -n "$agents_arg" ]] && RALPH_AGENTS="$agents_arg"

  # ── Resolve REPO_DIR and RALPH_DIR ───────────────────────────────────────
  # Unified model: RALPH_DIR = REPO_DIR/.ralph in ALL cases.
  # Lock files, TASKS.md, and harness metadata all live inside .ralph/,
  # which is tracked by git so agents can commit/push coordination files.
  if [[ -n "$repo" ]]; then
    repo="$(cd "$repo" && pwd)"  # resolve to absolute path
    [[ -d "${repo}/.git" ]] || die "--repo path is not a git repository: $repo"
    REPO_DIR="$repo"
    local slug
    slug=$(echo "$goal" | tr '[:upper:] ' '[:lower:]-' | tr -cd 'a-z0-9-' | cut -c1-30)
    RALPH_BRANCH="${branch:-ralph/${slug}-$(date +%s)}"
  else
    # Standalone: create a fresh git repo under ~/.ralph/upstream
    REPO_DIR="${HOME}/.ralph/upstream"
    RALPH_BRANCH="${branch:-main}"
    mkdir -p "$REPO_DIR"
    if [[ ! -d "${REPO_DIR}/.git" ]]; then
      git -C "$REPO_DIR" init -q
      git -C "$REPO_DIR" commit --allow-empty -m "init" -q
    fi
  fi

  # Always: .ralph/ lives inside the repo
  RALPH_DIR="${REPO_DIR}/.ralph"

  load_config  # derives TASK_ROOT=RALPH_DIR and all subpaths

  echo "${BOLD}Initializing RALPH harness v4...${NC}"
  mkdir -p     "$RALPH_DIR"     "$CURRENT_TASKS_DIR"     "$COMPLETED_TASKS_DIR"     "$FAILED_TASKS_DIR"     "$WORKSPACES_DIR"     "$LOGS_DIR"

  # ── Git setup ────────────────────────────────────────────────────────────
  # Allow agents to push back to this repo while a branch is checked out.
  # Required in both modes since agent workspaces clone REPO_DIR directly.
  git -C "$REPO_DIR" config receive.denyCurrentBranch updateInstead

  if [[ -n "$repo" ]]; then
    # Existing repo: create (or switch to) the ralph branch
    git -C "$REPO_DIR" checkout -b "$RALPH_BRANCH" 2>/dev/null ||       git -C "$REPO_DIR" checkout "$RALPH_BRANCH" 2>/dev/null || true
  fi

  # .ralph/.gitignore — commit coordination files, ignore runtime scratch
  cat > "${RALPH_DIR}/.gitignore" << 'GITIGNORE'
workspaces/
logs/
pids
costs.ndjson
*.stale
GITIGNORE

  # Convenience pointer for standalone so `load_config` finds state from any CWD
  if [[ -z "$repo" ]]; then
    mkdir -p "${HOME}/.ralph"
    printf 'RALPH_STATE="%s/.ralph/state"
source "$RALPH_STATE"
'       "$REPO_DIR" > "${HOME}/.ralph/state"
  fi

  # Write harness files
  cat > "${RALPH_DIR}/GOAL.md" << EOF
# Project Goal

$goal

## Agent Protocol

You are one of several parallel Claude Code agents. Read this every session.

### Session Workflow
1. \`cd ${REPO_DIR} && git pull --rebase origin ${RALPH_BRANCH}\` (or pull from upstream)
2. Read \`${TASKS_FILE}\` — this is the definitive task list
3. Check \`${CURRENT_TASKS_DIR}/\` for locked tasks — skip those
4. Check \`${COMPLETED_TASKS_DIR}/\` for done tasks — skip those
5. Pick the first pending task (defined in TASKS.md, no lock file)
6. Write your agent name to \`${CURRENT_TASKS_DIR}/<task_name>.lock\`
7. Commit and push the lock file immediately
   - If push rejected: someone else got it first — go back to step 3
8. Read the task description in TASKS.md carefully
9. Implement the task. Write tests. Run tests. Iterate until green.
10. Commit all work and push
11. \`git mv ${CURRENT_TASKS_DIR}/<task>.lock ${COMPLETED_TASKS_DIR}/<task>.lock\`
12. Commit and push
13. Check if all tasks are complete — if yes, you are done for this session
14. Otherwise return to step 2

### Quality Bar
- Every task that produces code must have tests
- All tests must pass before marking a task complete
- Pull and run tests after every upstream merge
EOF

  cat > "${RALPH_DIR}/CLAUDE.md" << EOF
# RALPH Agent Instructions

Read GOAL.md and TASKS.md before doing anything each session.

## Paths
- Repo:            ${REPO_DIR}
- Task list:       ${TASKS_FILE}
- Active locks:    ${CURRENT_TASKS_DIR}/
- Completed locks: ${COMPLETED_TASKS_DIR}/

## Git Commands
\`\`\`bash
# Start of session:
cd ${REPO_DIR}
git pull --rebase

# Lock a task:
echo "YourName" > ${CURRENT_TASKS_DIR}/<task>.lock
git add ${CURRENT_TASKS_DIR}/<task>.lock
git commit -m "lock: <task>"
git push   # if rejected, pick a different task

# Complete a task:
git add -A
git commit -m "<task>: <what you did>"
git push
git mv ${CURRENT_TASKS_DIR}/<task>.lock ${COMPLETED_TASKS_DIR}/<task>.lock
git commit -m "done: <task>"
git push
\`\`\`

## Context Hygiene
- Summarize long outputs, never dump hundreds of lines into context
- If a task is ambiguous, make a reasonable decision and document it
EOF

  # Empty TASKS.md — populated by plan command
  if [[ ! -f "$TASKS_FILE" ]]; then
    cat > "$TASKS_FILE" << 'EOF'
# Project Tasks

<!-- Tasks are generated by: ./ralph-harness.sh plan -->
<!-- Format: ## task_name (must be one word/underscores) followed by description -->
<!-- Agents work through these in order, locking and completing each one -->
EOF
  fi

  # Commit harness bootstrap files (.ralph/ is tracked; workspaces/ etc. are gitignored)
  git -C "$REPO_DIR" add "${RALPH_DIR}/" 2>/dev/null || true
  git -C "$REPO_DIR" commit -m "harness: initialized .ralph/ on ${RALPH_BRANCH}" -q 2>/dev/null || true

  save_config
  : > "$COST_FILE"

  printf '\n%s\n' "${BOLD}✓ Ready${NC}"
  printf '  Repo:    %s\n' "$REPO_DIR"
  printf '  Branch:  %s\n' "$RALPH_BRANCH"
  printf '  Agents:  %s\n' "$RALPH_AGENTS"
  printf '  Goal:    %s\n' "$goal"
  printf '\nNext: %s\n\n' "${BOLD}$0 plan${NC}"
}

# ─── Plan ─────────────────────────────────────────────────────────────────────
# Two-agent pipeline: planner writes TASKS.md, reviewer improves it.
# Then you review with task-review before running agents.
cmd_plan() {
  load_config
  [[ -f "${RALPH_DIR}/state" ]] || die "Run init first."
  [[ -f "${RALPH_DIR}/GOAL.md" ]] || die "GOAL.md not found. Run init first."

  echo "${BOLD}Planning phase — 2 agents will generate your task list${NC}"
  echo ""

  # ── Agent 1: Planner ────────────────────────────────────────────────────
  log "PLANNER" "Scanning repo and generating task list..."

  local planner_prompt
  planner_prompt="You are a senior software engineer planning a project.

Working directory: ${REPO_DIR}
Goal file: ${RALPH_DIR}/GOAL.md

1. Read the goal: cat ${RALPH_DIR}/GOAL.md
2. Scan the existing codebase: ls -la ${REPO_DIR}, find relevant files
3. Understand what already exists vs what needs to be built
4. Generate a complete, ordered task list in ${TASKS_FILE}

The TASKS.md format MUST be exactly:
## task_name_in_snake_case
depends: other_task, another_task
One or two sentence description of what this task involves.

## next_task_name
One or two sentence description (no depends line if no dependencies).

Rules for tasks:
- Task names: lowercase, underscores only, no spaces
- Add a "depends:" line when a task requires another to be complete first
  e.g. write_tests depends on: scaffold_project, implement_routes
- Order tasks roughly by dependency order (independent tasks first)
- Each task should be completable in one agent session (< 2 hours of work)
- Be specific — 'implement_jwt_auth' not 'add_security'
- Include tasks for: scaffolding, core features, tests, docs, dockerfile if relevant
- Aim for 8-15 tasks for a typical feature, more for larger projects
- Do NOT include tasks that already exist in the codebase

Write the file to: ${TASKS_FILE}
After writing, print: PLANNING_COMPLETE"

  local planner_result
  planner_result=$(printf '%s\n' "$planner_prompt" | claude -p \
    --model "$MODEL_PRIMARY" \
    --fallback-model "$MODEL_FALLBACK" \
    --append-system-prompt "You are a meticulous project planner. Be specific and thorough." \
    --dangerously-skip-permissions \
    --no-session-persistence \
    --output-format json \
    --tools "Bash,Read,Write,Glob,Grep" \
    2>/dev/null) || die "Planner agent failed"

  local planner_cost
  planner_cost=$(echo "$planner_result" | jq -r '.total_cost_usd // 0' 2>/dev/null) || planner_cost=0
  track_cost "PLANNER" "$planner_cost" "0"
  log "PLANNER" "Done | \$${planner_cost}"

  if [[ ! -f "$TASKS_FILE" ]] || ! grep -q "^## " "$TASKS_FILE"; then
    die "Planner did not write valid TASKS.md. Check ${LOGS_DIR}/PLANNER.log"
  fi

  echo ""

  # ── Agent 2: Reviewer ────────────────────────────────────────────────────
  log "REVIEWER" "Reviewing and improving task list..."

  local reviewer_prompt
  reviewer_prompt="You are a senior engineer reviewing a project task list.

Goal: cat ${RALPH_DIR}/GOAL.md
Current task list: cat ${TASKS_FILE}
Codebase: ls ${REPO_DIR}

Review the task list and improve it:
- Are any tasks missing? (edge cases, error handling, config, env vars, README?)
- Are any tasks redundant or too large? Split them if >2h of work.
- Is the ordering correct? (dependencies respected?)
- Are task names clear and specific?
- Are there enough test tasks?

Rewrite ${TASKS_FILE} with your improvements.
Keep the same format:
## task_name
Description.

After writing, print: REVIEW_COMPLETE"

  local reviewer_result
  reviewer_result=$(printf '%s\n' "$reviewer_prompt" | claude -p \
    --model "$MODEL_PRIMARY" \
    --fallback-model "$MODEL_FALLBACK" \
    --append-system-prompt "You are a critical reviewer. Remove bloat, add what is missing." \
    --dangerously-skip-permissions \
    --no-session-persistence \
    --output-format json \
    --tools "Bash,Read,Write,Glob,Grep" \
    2>/dev/null) || die "Reviewer agent failed"

  local reviewer_cost
  reviewer_cost=$(echo "$reviewer_result" | jq -r '.total_cost_usd // 0' 2>/dev/null) || reviewer_cost=0
  track_cost "REVIEWER" "$reviewer_cost" "0"
  log "REVIEWER" "Done | \$${reviewer_cost}"

  echo ""
  echo "${BOLD}═══════════════════════════════════════${NC}"
  echo "${BOLD}  Generated Task List${NC}"
  echo "${BOLD}═══════════════════════════════════════${NC}"
  echo ""
  cat "$TASKS_FILE"
  echo ""
  echo "${BOLD}═══════════════════════════════════════${NC}"

  local total
  total=$(tasks_list_all | wc -l | tr -d ' ')
  echo ""
  printf '  %s tasks generated | Planning cost: $%s\n' \
    "$total" "$(total_cost)"
  echo ""
  echo "Review and edit: ${BOLD}$0 task-review${NC}"
  echo "Start agents:    ${BOLD}$0 run --agents 4${NC}"
  echo ""
}

# ─── Task Review ─────────────────────────────────────────────────────────────
cmd_task_review() {
  load_config
  [[ -f "$TASKS_FILE" ]] || die "No TASKS.md found. Run: $0 plan"

  while true; do
    echo ""
    echo "${BOLD}Current Task List${NC}"
    echo "─────────────────────────────────────────"
    echo ""

    # Print tasks with indices
    local i=1
    local task
    for task in $(tasks_list_all); do
      local desc
      desc=$(task_description "$task")
      local status="pending"
      [[ -f "${CURRENT_TASKS_DIR}/${task}.lock" ]] && status="locked"
      [[ -f "${COMPLETED_TASKS_DIR}/${task}.lock" ]] && status="done"
      printf '  %2d) %-35s %s\n' "$i" "$task" "${DIM}${desc:0:45}...${NC}"
      i=$((i + 1))
    done

    echo ""
    echo "─────────────────────────────────────────"
    echo "  [a] Add task    [r] Remove task"
    echo "  [e] Open in editor    [d] Done reviewing"
    echo ""
    printf "Choice: "
    read -r choice

    case "$choice" in
      a|add)
        printf "Task name (snake_case): "
        read -r new_name
        new_name=$(echo "$new_name" | tr ' ' '_' | tr -cd 'a-z0-9_')
        [[ -z "$new_name" ]] && { echo "Invalid name."; continue; }
        printf "Description: "
        read -r new_desc
        printf '\n## %s\n%s\n' "$new_name" "$new_desc" >> "$TASKS_FILE"
        echo "✓ Added: $new_name"
        # Commit the addition
        git -C "$REPO_DIR" add "$TASKS_FILE" 2>/dev/null || true
        git -C "$REPO_DIR" commit -m "tasks: add ${new_name}" -q 2>/dev/null || true
        ;;
      r|rm|remove)
        printf "Task name to remove: "
        read -r rm_name
        if grep -q "^## ${rm_name}$" "$TASKS_FILE"; then
          # Remove the task block using python3 (portable)
          python3 - << PYEOF
with open('${TASKS_FILE}', 'r') as f:
    lines = f.readlines()
out = []
skip = False
for line in lines:
    if line.strip() == '## ${rm_name}':
        skip = True
        continue
    if skip and line.startswith('## '):
        skip = False
    if not skip:
        out.append(line)
with open('${TASKS_FILE}', 'w') as f:
    f.writelines(out)
print('Removed: ${rm_name}')
PYEOF
          git -C "$REPO_DIR" add "$TASKS_FILE" 2>/dev/null || true
          git -C "$REPO_DIR" commit -m "tasks: remove ${rm_name}" -q 2>/dev/null || true
        else
          echo "Task not found: $rm_name"
        fi
        ;;
      e|edit)
        ${EDITOR:-vi} "$TASKS_FILE"
        git -C "$REPO_DIR" add "$TASKS_FILE" 2>/dev/null || true
        git -C "$REPO_DIR" commit -m "tasks: manual edits" -q 2>/dev/null || true
        ;;
      d|done|"")
        echo ""
        echo "${BOLD}Task list finalized.${NC}"
        local total
        total=$(tasks_list_all | wc -l | tr -d ' ')
        echo "  $total tasks ready for agents."
        echo ""
        echo "Start agents: ${BOLD}$0 run --agents 4${NC}"
        echo ""
        break
        ;;
      *)
        echo "Unknown option."
        ;;
    esac
  done
}

# ─── Task add/rm shortcuts ────────────────────────────────────────────────────
cmd_task_add() {
  load_config
  local name="${1:-}" desc="${2:-}"
  [[ -z "$name" ]] && die "Usage: $0 task-add <task_name> \"<description>\""
  name=$(echo "$name" | tr ' ' '_' | tr -cd 'a-z0-9_')
  printf '\n## %s\n%s\n' "$name" "$desc" >> "$TASKS_FILE"
  git -C "$REPO_DIR" add "$TASKS_FILE" 2>/dev/null || true
  git -C "$REPO_DIR" commit -m "tasks: add ${name}" -q 2>/dev/null || true
  echo "✓ Added task: $name"
}

cmd_task_rm() {
  load_config
  local name="${1:-}"
  [[ -z "$name" ]] && die "Usage: $0 task-rm <task_name>"
  if ! grep -q "^## ${name}$" "$TASKS_FILE"; then
    die "Task not found: $name"
  fi
  python3 - << PYEOF
with open('${TASKS_FILE}', 'r') as f:
    lines = f.readlines()
out = []
skip = False
for line in lines:
    if line.strip() == '## ${name}':
        skip = True
        continue
    if skip and line.startswith('## '):
        skip = False
    if not skip:
        out.append(line)
with open('${TASKS_FILE}', 'w') as f:
    f.writelines(out)
PYEOF
  git -C "$REPO_DIR" add "$TASKS_FILE" 2>/dev/null || true
  git -C "$REPO_DIR" commit -m "tasks: remove ${name}" -q 2>/dev/null || true
  echo "✓ Removed task: $name"
}

# ─── Agent Worker ─────────────────────────────────────────────────────────────
agent_worker() {
  local agent_name="$1"
  local workspace="${WORKSPACES_DIR}/${agent_name}"
  local role
  role=$(agent_role "$agent_name")
  local session_num=0

  log "$agent_name" "Starting | ${role:0:50}..."

  # Clone workspace from REPO_DIR (works for both --repo and standalone modes)
  if [[ ! -d "${workspace}/.git" ]]; then
    git clone "$REPO_DIR" "$workspace" -q 2>/dev/null
    git -C "$workspace" checkout "$RALPH_BRANCH" -q 2>/dev/null || true
    git -C "$workspace" remote set-url origin "$REPO_DIR" 2>/dev/null || true
    log "$agent_name" "Workspace ready (cloned from $REPO_DIR)"
  fi

  local agent_system_prompt
  agent_system_prompt="You are agent \"${agent_name}\" in a parallel coding team.
${role}
Repo: ${REPO_DIR}
Branch: ${RALPH_BRANCH}
Task list: ${TASKS_FILE}
Your workspace: ${workspace}
Always cd into ${workspace} before any operations.
Follow the protocol in ${RALPH_DIR}/GOAL.md exactly.
At the end of your session emit:
SESSION_RESULT: {\"task_completed\":\"<task>\",\"tests_passing\":<true|false>,\"next_suggested_task\":\"<task>\"}"

  local session_prompt
  session_prompt="Working directory: ${workspace}

Run these steps:
  cd ${workspace}
  git fetch origin && git pull --rebase origin ${RALPH_BRANCH}
  cat ${RALPH_DIR}/GOAL.md
  cat ${TASKS_FILE}
  ls ${CURRENT_TASKS_DIR}/ ${COMPLETED_TASKS_DIR}/

Find the first pending task (in TASKS.md, no .lock file in current_tasks/ or completed_tasks/).
Lock it, implement it with tests, push, mark complete.
Keep working through tasks until none remain or session limit is reached.
Emit SESSION_RESULT: {...} at the very end."

  while true; do
    session_num=$((session_num + 1))

    # Check completion and budget before each session
    if tasks_all_complete 2>/dev/null; then
      log "$agent_name" "All tasks complete. Stopping."
      break
    fi

    if ! check_budget 2>/dev/null; then
      log "$agent_name" "Budget exceeded (\$${RALPH_BUDGET:-?}). Stopping."
      break
    fi

    log "$agent_name" "Session $session_num"

    # Sync workspace
    git -C "$workspace" fetch origin -q 2>/dev/null || true
    git -C "$workspace" pull --rebase origin "$RALPH_BRANCH" -q 2>/dev/null || true

    # Release any stale locks before starting
    release_stale_locks

    local session_cost=0
    local last_result=""

    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      local etype
      etype=$(printf '%s' "$line" | jq -r '.type // empty' 2>/dev/null) || continue

      case "$etype" in

        system)
          # Init event — log model selected (may differ from request due to fallback)
          local model
          model=$(printf '%s' "$line" | jq -r '.model // empty' 2>/dev/null) || true
          [[ -n "$model" ]] && log "$agent_name" "Model: $model"
          ;;

        stream_event)
          # Live token stream — only show reasoning text at verbose >= 2
          # Tool input JSON streams through here too (input_json_delta), skip it
          local delta_type token
          delta_type=$(printf '%s' "$line" | jq -r '.event.delta.type // empty' 2>/dev/null) || true
          if [[ "$delta_type" == "text_delta" ]]; then
            token=$(printf '%s' "$line" | jq -r '.event.delta.text // empty' 2>/dev/null) || true
            if [[ -n "$token" ]]; then
              if [[ "$RALPH_VERBOSE" -ge 2 ]]; then
                # Verbose: show reasoning inline with dim styling
                printf "${DIM}%s${NC}" "$token"
              fi
              # Always accumulate to last_result (handled via result event)
            fi
          fi
          ;;

        assistant)
          # Tool call(s) announced — extract name + input for display
          printf '\n'
          local tool_json tool_name tool_input
          tool_json=$(printf '%s' "$line" | \
            jq -c '.message.content[]? | select(.type=="tool_use") | {name,input}' \
            2>/dev/null | head -1) || tool_json=""

          if [[ -n "$tool_json" ]]; then
            tool_name=$(printf '%s' "$tool_json" | jq -r '.name // ""' 2>/dev/null) || tool_name=""
            tool_input=$(printf '%s' "$tool_json" | jq -r '.input // {}' 2>/dev/null) || tool_input=""

            # Level 0: just the tool name (original behaviour)
            log "$agent_name" "↳ ${tool_name}"

            if [[ "$RALPH_VERBOSE" -ge 1 && -n "$tool_input" ]]; then
              # Level 1: show the key input field (command, path, etc.)
              local display_input
              # Try common input field names in order of usefulness
              display_input=$(printf '%s' "$tool_input" | \
                jq -r '.command // .path // .pattern // .query // (. | tostring)' \
                2>/dev/null | head -1 | cut -c1-120) || display_input=""
              [[ -n "$display_input" ]] && \
                printf "    ${DIM}└─ %s${NC}\n" "$display_input"
            fi
          fi

          # Also print any text content in this assistant turn (reasoning)
          if [[ "$RALPH_VERBOSE" -ge 2 ]]; then
            local reasoning
            reasoning=$(printf '%s' "$line" | \
              jq -r '.message.content[]? | select(.type=="text") | .text' \
              2>/dev/null) || reasoning=""
            if [[ -n "$reasoning" ]]; then
              printf "${DIM}%s${NC}\n" "${reasoning:0:300}"
            fi
          fi
          ;;

        tool_result)
          # Tool output — only shown at verbose >= 2
          if [[ "$RALPH_VERBOSE" -ge 2 ]]; then
            local tool_out
            tool_out=$(printf '%s' "$line" | \
              jq -r '.content[]? | select(.type=="tool_result") | .content[]? | .text // empty' \
              2>/dev/null | head -20) || tool_out=""
            if [[ -z "$tool_out" ]]; then
              # Alternate structure
              tool_out=$(printf '%s' "$line" | \
                jq -r '.content // empty' 2>/dev/null | head -5) || tool_out=""
            fi
            if [[ -n "$tool_out" ]]; then
              local truncated
              truncated=$(printf '%s' "$tool_out" | head -10)
              local color
              color=$(agent_color "$agent_name")
              printf "${DIM}    ┌─ output ───────────────────\n"
              printf '%s' "$truncated" | while IFS= read -r out_line; do
                printf "    │ %s\n" "${out_line:0:100}"
              done
              printf "    └────────────────────────────${NC}\n"
            fi
          fi
          ;;

        result)
          printf '\n'
          session_cost=$(printf '%s' "$line" | jq -r '.total_cost_usd // 0' 2>/dev/null) || session_cost=0
          last_result=$(printf '%s' "$line" | jq -r '.result // ""' 2>/dev/null) || last_result=""
          local is_err
          is_err=$(printf '%s' "$line" | jq -r '.is_error // false' 2>/dev/null) || is_err=false
          track_cost "$agent_name" "$session_cost" "$session_num"
          log "$agent_name" "Session done | \$${session_cost} | total: \$$(total_cost) | err:$is_err"

          # At any verbosity, show the final result summary
          if [[ -n "$last_result" && "$RALPH_VERBOSE" -ge 1 ]]; then
            local summary
            summary=$(printf '%s' "$last_result" | head -5 | cut -c1-200)
            local color
            color=$(agent_color "$agent_name")
            printf "${color}[🐾 %-12s]${NC} ${DIM}%s${NC}\n" "$agent_name" "$summary"
          fi
          ;;

      esac

    done < <(
      printf '%s\n' "$session_prompt" | claude -p \
        --model "$MODEL_PRIMARY" \
        --fallback-model "$MODEL_FALLBACK" \
        --append-system-prompt "$agent_system_prompt" \
        --dangerously-skip-permissions \
        --no-session-persistence \
        --output-format stream-json \
        --verbose \
        --max-turns 50 \
        --tools "Bash,Read,Write,Edit,Glob,Grep" \
        2>> "${LOGS_DIR}/${agent_name}_err.log"
    ) || {
      log "$agent_name" "Exited non-zero. Retrying in 5s..."
      sleep 5
      continue
    }

    # Parse SESSION_RESULT
    if echo "$last_result" | grep -q "SESSION_RESULT:"; then
      local sr
      sr=$(echo "$last_result" | grep -o 'SESSION_RESULT: {[^}]*}' | sed 's/SESSION_RESULT: //')
      if [[ -n "$sr" ]]; then
        local done_task tests next_task
        done_task=$(echo "$sr" | jq -r '.task_completed // "?"' 2>/dev/null) || true
        tests=$(echo "$sr" | jq -r '.tests_passing // "?"' 2>/dev/null) || true
        next_task=$(echo "$sr" | jq -r '.next_suggested_task // ""' 2>/dev/null) || true
        log "$agent_name" "✓ $done_task | tests:$tests | next: $next_task"
      fi
    fi

    # Check if all tasks done after this session
    if tasks_all_complete 2>/dev/null; then
      log "$agent_name" "🎉 All tasks complete!"
      break
    fi

    sleep 3
  done
}

# ─── Run ─────────────────────────────────────────────────────────────────────
cmd_run() {
  load_config
  [[ -f "${RALPH_DIR}/state" ]] || die "Run init first."

  local num_agents=4
  local budget=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --agents|-n)  num_agents="$2"; shift 2 ;;
      --budget)     budget="$2"; export RALPH_BUDGET="$2"; shift 2 ;;
      --agents=*)   num_agents="${1#--agents=}"; shift ;;
      -v|--verbose) export RALPH_VERBOSE=1; shift ;;
      -vv)          export RALPH_VERBOSE=2; shift ;;
      *)            die "Unknown flag: $1" ;;
    esac
  done

  # Validate task list exists and has tasks
  if ! grep -q "^## " "$TASKS_FILE" 2>/dev/null; then
    die "No tasks found in TASKS.md. Run: $0 plan"
  fi

  local total_tasks
  total_tasks=$(tasks_list_all | wc -l | tr -d ' ')
  local done_tasks
  done_tasks=$(ls "${COMPLETED_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || done_tasks=0

  # Parse agent names from RALPH_AGENTS
  local agent_list=()
  IFS=',' read -ra agent_list <<< "$RALPH_AGENTS"

  [[ $num_agents -gt ${#agent_list[@]} ]] && num_agents=${#agent_list[@]}

  printf '\n%s\n' "${BOLD}RALPH Harness v4${NC}"
  printf '  Repo:     %s\n' "$REPO_DIR"
  printf '  Branch:   %s\n' "$RALPH_BRANCH"
  printf '  Tasks:    %s total, %s remaining\n' "$total_tasks" "$((total_tasks - done_tasks))"
  printf '  Agents:   %s\n' "$num_agents"
  printf '  Budget:   %s\n' "${budget:-unlimited}"
  printf '  Primary:  %s  |  Fallback: %s\n\n' "$MODEL_PRIMARY" "$MODEL_FALLBACK"

  : > "$PIDS_FILE"
  trap cmd_stop INT TERM

  local i=0
  while [[ $i -lt $num_agents ]]; do
    local name="${agent_list[$i]}"
    log "HARNESS" "Spawning $name..."
    agent_worker "$name" &
    echo "${name}:$!" >> "$PIDS_FILE"
    sleep 0.3
    i=$((i + 1))
  done

  printf '\n'
  log "HARNESS" "$num_agents agents running | stop: Ctrl+C | monitor: $0 status"
  wait

  # Auto-report when all agents exit
  if tasks_all_complete 2>/dev/null; then
    echo ""
    log "HARNESS" "🎉 All tasks complete! Generating report..."
    cmd_report
  fi
}

# ─── Stop ────────────────────────────────────────────────────────────────────
cmd_stop() {
  printf '\n'
  log "HARNESS" "Stopping..."
  if [[ -f "$PIDS_FILE" ]]; then
    while IFS=: read -r name pid; do
      kill -TERM "$pid" 2>/dev/null && log "HARNESS" "Stopped $name" || true
    done < "$PIDS_FILE"
  fi
  rm -f "$PIDS_FILE"
  log "HARNESS" "Total spend: \$$(total_cost)"
}

# ─── Status ───────────────────────────────────────────────────────────────────
cmd_status() {
  load_config

  printf '\n%s\n%s\n\n' "${BOLD}RALPH Status${NC}" "────────────────────────────────────"

  if [[ -f "${RALPH_DIR}/GOAL.md" ]]; then
    local goal
    goal=$(grep -v "^#" "${RALPH_DIR}/GOAL.md" | head -3 | tr '\n' ' ')
    printf 'Goal: %s\n\n' "${goal:0:80}..."
  fi

  printf '%s  %s  %s\n\n' \
    "Repo: ${REPO_DIR}" \
    "Branch: ${RALPH_BRANCH}" \
    "Spend: \$$(total_cost)"

  printf '%s\n' "${BOLD}Agents:${NC}"
  if [[ -f "$PIDS_FILE" ]]; then
    while IFS=: read -r name pid; do
      local c
      c=$(agent_color "$name")
      if kill -0 "$pid" 2>/dev/null; then
        printf '  %s🐾 %-14s%s pid:%-8s ● running\n' "$c" "$name" "$NC" "$pid"
      else
        printf '  ⚫ %-14s stopped\n' "$name"
      fi
    done < "$PIDS_FILE"
  else
    printf '  (none running)\n'
  fi

  printf '\n%s\n' "${BOLD}Tasks:${NC}"
  local all_tasks
  all_tasks=$(tasks_list_all 2>/dev/null) || all_tasks=""
  for task in $all_tasks; do
    local status_sym=" "
    local status_color="$DIM"
    local extra=""
    if [[ -f "${COMPLETED_TASKS_DIR}/${task}.lock" ]]; then
      status_sym="✓"; status_color=$'\033[32m'
    elif [[ -f "${CURRENT_TASKS_DIR}/${task}.lock" ]]; then
      local agent_holding
      agent_holding=$(cat "${CURRENT_TASKS_DIR}/${task}.lock" 2>/dev/null)
      status_sym="~"; status_color=$'\033[33m'
      extra=" ($agent_holding)"
    elif [[ -f "${FAILED_TASKS_DIR}/${task}.lock" ]]; then
      status_sym="✗"; status_color=$'\033[31m'
    elif ! task_deps_satisfied "$task" 2>/dev/null; then
      local deps
      deps=$(task_dependencies "$task")
      status_sym="⏸"; status_color=$'\033[38;5;244m'
      extra=" (blocked on: $deps)"
    fi
    printf '  %s%s %-35s%s%s\n' "$status_color" "$status_sym" "$task" "$extra" "$NC"
  done

  local total done_c locked_c
  total=$(echo "$all_tasks" | grep -c . 2>/dev/null) || total=0
  done_c=$(ls "${COMPLETED_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || done_c=0
  locked_c=$(ls "${CURRENT_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || locked_c=0
  printf '\n  %s/%s done, %s in progress\n' "$done_c" "$total" "$locked_c"

  printf '\n%s\n' "${BOLD}Recent commits:${NC}"
  git -C "$REPO_DIR" log --oneline -6 2>/dev/null | sed 's/^/  /' || true
  printf '\n'
}

# ─── Report ───────────────────────────────────────────────────────────────────
cmd_report() {
  load_config

  local report_file="${RALPH_DIR}/REPORT.md"
  local total done_c
  total=$(tasks_list_all | wc -l | tr -d ' ') || total=0
  done_c=$(ls "${COMPLETED_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || done_c=0

  cat > "$report_file" << EOF
# RALPH Project Report

Generated: $(date)
Branch: ${RALPH_BRANCH}
Total cost: \$$(total_cost)

## Summary
- Tasks defined: $total
- Tasks completed: $done_c
- Tasks remaining: $((total - done_c))

## Completed Tasks
EOF

  for f in "${COMPLETED_TASKS_DIR}"/*.lock; do
    [[ -f "$f" ]] || continue
    local task_name
    task_name=$(basename "$f" .lock)
    local agent_name
    agent_name=$(cat "$f" 2>/dev/null) || agent_name="unknown"
    local desc
    desc=$(task_description "$task_name")
    printf -- '- **%s** (by %s): %s\n' "$task_name" "$agent_name" "$desc" >> "$report_file"
  done

  if [[ -n "$(tasks_list_pending)" ]]; then
    echo "" >> "$report_file"
    echo "## Incomplete Tasks" >> "$report_file"
    for task in $(tasks_list_pending); do
      echo "- $task" >> "$report_file"
    done
  fi

  printf '\n%s\n' "${BOLD}Report written to: ${report_file}${NC}"
  cat "$report_file"
}

# ─── Done / PR ───────────────────────────────────────────────────────────────
cmd_done() {
  load_config

  local open_pr=0
  local pr_base="main"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --pr)       open_pr=1; shift ;;
      --base)     pr_base="$2"; shift 2 ;;
      *)          shift ;;
    esac
  done

  cmd_stop 2>/dev/null || true
  cmd_report

  if [[ "$open_pr" -eq 1 ]]; then
    if ! command -v gh &>/dev/null; then
      printf '\n[33mWARNING: gh CLI not found. Install it to open PRs automatically.\033[0m\n'
      printf 'Install: brew install gh  then  gh auth login\n\n'
    else
      log "HARNESS" "Opening PR: ${RALPH_BRANCH} → ${pr_base}..."

      # Build PR body from REPORT.md
      local pr_body="${RALPH_DIR}/REPORT.md"
      local pr_title
      pr_title=$(head -1 "${RALPH_DIR}/GOAL.md" | sed 's/^# //')

      git -C "$REPO_DIR" push origin "$RALPH_BRANCH" 2>/dev/null || true

      gh pr create \
        --repo "$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || echo ".")" \
        --base "$pr_base" \
        --head "$RALPH_BRANCH" \
        --title "ralph: ${pr_title}" \
        --body-file "$pr_body" \
        2>/dev/null && log "HARNESS" "✓ PR opened" || \
        log "HARNESS" "PR creation failed — push branch manually and open PR in GitHub"
    fi
  else
    printf '\nTo open a PR: %s\n\n' "${BOLD}$0 done --pr [--base main]${NC}"
  fi
}

# ─── Dashboard ───────────────────────────────────────────────────────────────
# Live-updating TUI that redraws in-place every RALPH_DASH_INTERVAL seconds.
# Run in a second terminal while agents run in the first:
#   ./ralph-harness.sh dashboard
cmd_dashboard() {
  load_config

  local interval="${RALPH_DASH_INTERVAL:-3}"
  local show_logs="${1:-}"           # pass "logs" to show recent log tail too

  # ANSI codes
  local CLEAR_SCREEN=$'\033[2J'
  local HOME_CURSOR=$'\033[H'
  local HIDE_CURSOR=$'\033[?25l'
  local SHOW_CURSOR=$'\033[?25h'
  local GREEN=$'\033[32m'
  local YELLOW=$'\033[33m'
  local RED=$'\033[31m'
  local GREY=$'\033[38;5;244m'
  local CYAN=$'\033[38;5;123m'

  # Restore cursor on exit
  trap "printf '%s' '${SHOW_CURSOR}'; tput cnorm 2>/dev/null || true; printf '\n'" EXIT INT TERM

  printf '%s' "${HIDE_CURSOR}"

  while true; do
    # ── Collect data ──────────────────────────────────────────────────────
    local all_tasks total_count done_count active_count failed_count blocked_count pending_count
    all_tasks=$(tasks_list_all 2>/dev/null) || all_tasks=""
    total_count=$(echo "$all_tasks" | grep -c . 2>/dev/null) || total_count=0
    done_count=$(ls "${COMPLETED_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || done_count=0
    active_count=$(ls "${CURRENT_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || active_count=0
    failed_count=$(ls "${FAILED_TASKS_DIR}"/*.lock 2>/dev/null | wc -l | tr -d ' ') || failed_count=0

    # Progress percentage
    local pct=0
    [[ "$total_count" -gt 0 ]] && pct=$(( done_count * 100 / total_count ))

    # Progress bar (40 chars wide)
    local bar_width=40
    local filled=$(( pct * bar_width / 100 ))
    local empty=$(( bar_width - filled ))
    local bar=""
    local i=0
    while [[ $i -lt $filled ]]; do bar="${bar}█"; i=$((i+1)); done
    while [[ $i -lt $bar_width ]]; do bar="${bar}░"; i=$((i+1)); done

    # Spend
    local spend
    spend=$(total_cost)

    # Agents alive
    local agents_alive=0 agents_total=0 agent_lines=""
    if [[ -f "$PIDS_FILE" ]]; then
      while IFS=: read -r name pid; do
        agents_total=$((agents_total + 1))
        local c
        c=$(agent_color "$name")
        if kill -0 "$pid" 2>/dev/null; then
          agents_alive=$((agents_alive + 1))
          # Find what task this agent currently holds
          local held_task=""
          local lf
          for lf in "${CURRENT_TASKS_DIR}"/*.lock; do
            [[ -f "$lf" ]] && [[ "$(cat "$lf" 2>/dev/null)" == "$name" ]] &&               held_task=$(basename "$lf" .lock) && break
          done
          local activity="${held_task:-idle}"
          agent_lines="${agent_lines}  ${c}● %-12s${NC}  pid:%-7s  %s\n@@${name}@@${pid}@@${activity}"
        else
          agent_lines="${agent_lines}  ${GREY}⚫ %-12s${NC}  stopped\n@@${name}@@${pid}@@stopped"
        fi
      done < "$PIDS_FILE"
    fi

    # Recent commits (last 5)
    local recent_commits
    recent_commits=$(git -C "$REPO_DIR" log --oneline -5 2>/dev/null |       sed "s/^/${GREY}  /; s/$/${NC}/") || recent_commits="  (none yet)"

    # Last log lines per active agent (for --logs mode)
    local recent_logs=""
    if [[ "$show_logs" == "logs" && -d "$LOGS_DIR" ]]; then
      for lf in "${LOGS_DIR}"/*.log; do
        [[ -f "$lf" ]] || continue
        local aname
        aname=$(basename "$lf" .log)
        local last_line
        last_line=$(tail -1 "$lf" 2>/dev/null | sed 's/.*\] \[.*\] //') || last_line=""
        [[ -n "$last_line" ]] &&           recent_logs="${recent_logs}  $(agent_color "$aname")${aname}${NC}: ${GREY}${last_line:0:70}${NC}\n"
      done
    fi

    # ── Render ────────────────────────────────────────────────────────────
    # Move to top-left and redraw everything in one printf to avoid flicker
    printf '%s%s' "${CLEAR_SCREEN}" "${HOME_CURSOR}"

    # Header
    printf "${BOLD}${CYAN}  RALPH Dashboard${NC}  %s  ${GREY}refresh: %ss  Ctrl+C to exit${NC}\n"       "$(date '+%H:%M:%S')" "$interval"
    printf "${GREY}  ─────────────────────────────────────────────────────────────${NC}\n"

    # Repo / branch / cost
    printf "  ${DIM}repo${NC}    %s\n" "${REPO_DIR}"
    printf "  ${DIM}branch${NC}  %s\n" "${RALPH_BRANCH}"
    printf "  ${DIM}spend${NC}   ${YELLOW}\$%s${NC}" "$spend"
    [[ -n "${RALPH_BUDGET:-}" && "${RALPH_BUDGET:-0}" != "0" ]] &&       printf "  ${GREY}/ \$%s budget${NC}" "$RALPH_BUDGET"
    printf "\n\n"

    # Progress bar
    local bar_color="${GREEN}"
    [[ "$pct" -lt 30 ]] && bar_color="${RED}"
    [[ "$pct" -ge 30 && "$pct" -lt 70 ]] && bar_color="${YELLOW}"
    printf "  ${BOLD}Progress${NC}  %s%s${NC}  ${BOLD}%3d%%${NC}  %s/%s tasks\n"       "$bar_color" "$bar" "$pct" "$done_count" "$total_count"
    printf "\n"

    # Agent status
    printf "  ${BOLD}Agents${NC}  ${GREEN}%s alive${NC}  /  %s total\n"       "$agents_alive" "$agents_total"

    if [[ -n "$agent_lines" ]]; then
      # Print agent lines (stored as template strings with @@ separators)
      local agent_entry
      echo "$agent_lines" | while IFS= read -r agent_entry; do
        [[ "$agent_entry" == @@*@@*@@* ]] && continue  # skip metadata lines
        [[ -z "$agent_entry" ]] && continue
        # Reconstruct color codes and print
        printf "  ${agent_entry}\n" 2>/dev/null || true
      done
      # Simpler approach — rebuild from pids file directly
      if [[ -f "$PIDS_FILE" ]]; then
        while IFS=: read -r name pid; do
          local c
          c=$(agent_color "$name")
          local held_task="" status_icon status_text
          for lf in "${CURRENT_TASKS_DIR}"/*.lock; do
            [[ -f "$lf" ]] && [[ "$(cat "$lf" 2>/dev/null)" == "$name" ]] &&               held_task=$(basename "$lf" .lock) && break
          done
          if kill -0 "$pid" 2>/dev/null; then
            local activity="${held_task:-idle}"
            printf "  ${c}⚔ %-13s${NC} ${GREY}pid:%-7s${NC}  %s\n" "$name" "$pid" "$activity"
          else
            printf "  ${GREY}⚫ %-13s${NC} ${GREY}stopped${NC}\n" "$name"
          fi
        done < "$PIDS_FILE"
      fi
    else
      printf "  ${GREY}(no agents running — start with: $0 run --agents 4)${NC}\n"
    fi

    printf "\n"

    # Task list — all tasks with status symbols
    printf "  ${BOLD}Tasks${NC}\n"
    local task
    for task in $all_tasks; do
      local sym col note=""
      if [[ -f "${COMPLETED_TASKS_DIR}/${task}.lock" ]]; then
        sym="✓"; col="${GREEN}"
        note=$(cat "${COMPLETED_TASKS_DIR}/${task}.lock" 2>/dev/null)
        note=" ${GREY}← ${note}${NC}"
      elif [[ -f "${CURRENT_TASKS_DIR}/${task}.lock" ]]; then
        sym="~"; col="${YELLOW}"
        note=$(cat "${CURRENT_TASKS_DIR}/${task}.lock" 2>/dev/null)
        note=" ${YELLOW}← ${note} working...${NC}"
      elif [[ -f "${FAILED_TASKS_DIR}/${task}.lock" ]]; then
        sym="✗"; col="${RED}"; note=" ${RED}← failed${NC}"
      elif ! task_deps_satisfied "$task" 2>/dev/null; then
        sym="⏸"; col="${GREY}"
        local deps
        deps=$(task_dependencies "$task")
        note=" ${GREY}← blocked on: ${deps}${NC}"
      else
        sym=" "; col="${GREY}"
      fi
      printf "  ${col}%s${NC} %-35s%s\n" "$sym" "$task" "$note"
    done

    printf "\n"

    # Recent commits
    printf "  ${BOLD}Recent commits${NC}\n"
    git --no-pager -C "$REPO_DIR" log --oneline -5       --format="  ${GREY}%h${NC} %s  ${GREY}(%cr)${NC}" 2>/dev/null ||       printf "  ${GREY}(none yet)${NC}\n"

    # Recent log activity (optional)
    if [[ "$show_logs" == "logs" ]]; then
      printf "\n  ${BOLD}Last activity${NC}\n"
      local logf
      for logf in "${LOGS_DIR}"/*.log; do
        [[ -f "$logf" ]] || continue
        local aname
        aname=$(basename "$logf" .log)
        [[ "$aname" == *"_err"* ]] && continue
        local last
        last=$(tail -1 "$logf" 2>/dev/null | sed 's/\[.*\] \[.*\] //') || last=""
        [[ -n "$last" ]] &&           printf "  $(agent_color "$aname")%-13s${NC} ${GREY}%s${NC}\n"             "$aname" "${last:0:65}"
      done
    fi

    # Footer
    printf "\n  ${GREY}─────────────────────────────────────────────────────────────${NC}\n"

    # Auto-exit if all done
    if tasks_all_complete 2>/dev/null; then
      printf "\n  ${GREEN}${BOLD}🎉 ALL TASKS COMPLETE${NC}\n\n"
      break
    fi

    sleep "$interval"
  done

  printf '%s' "${SHOW_CURSOR}"
}

# ─── Logs ────────────────────────────────────────────────────────────────────
cmd_logs() {
  load_config
  local agent="${1:-}"
  if [[ -n "$agent" ]]; then
    [[ -f "${LOGS_DIR}/${agent}.log" ]] || die "No log: $agent"
    tail -f "${LOGS_DIR}/${agent}.log"
  else
    local logs=("${LOGS_DIR}"/*.log)
    [[ -f "${logs[0]:-}" ]] || die "No logs in $LOGS_DIR"
    tail -f "${logs[@]}"
  fi
}

# ─── Clean ───────────────────────────────────────────────────────────────────
cmd_clean() {
  load_config
  cmd_stop 2>/dev/null || true
  read -rp "Delete workspaces + logs? [y/N] " c
  [[ "$c" == "y" ]] || { echo "Aborted."; exit 0; }
  rm -rf "$WORKSPACES_DIR" "$LOGS_DIR" "$PIDS_FILE" "$COST_FILE"
  echo "Cleaned."
}

# ─── Entrypoint ───────────────────────────────────────────────────────────────
main() {
  local cmd="${1:-help}"
  shift || true
  case "$cmd" in
    init)         cmd_init "$@" ;;
    plan)         cmd_plan "$@" ;;
    task-review)  cmd_task_review "$@" ;;
    task-add)     cmd_task_add "$@" ;;
    task-rm)      cmd_task_rm "$@" ;;
    run)          cmd_run "$@" ;;
    stop)         cmd_stop ;;
    status)       cmd_status ;;
    dashboard)    cmd_dashboard "$@" ;;
    dash)         cmd_dashboard "$@" ;;
    logs)         cmd_logs "$@" ;;
    report)       cmd_report ;;
    done)         cmd_done "$@" ;;
    clean)        cmd_clean ;;
    help|--help|-h) cat << 'HELP'
RALPH Harness v4 — Parallel Claude Code Agent Orchestrator

Commands:
  init [options] "<goal>"    Initialize project
    --repo /path             Point at existing git repo
    --branch <name>          Branch name (default: ralph/<slug>)
    --agents "A,B,C"         Comma-separated agent names
    --budget 20              Stop when spend exceeds $20

  plan                       Two-agent task generation + review
  task-review                Interactive task list editor
  task-add <name> "<desc>"   Add a single task
  task-rm  <name>            Remove a single task

  run [--agents N]           Spawn N agents (stops when all tasks done)
       [--budget $X]
       [-v|--verbose]          Show tool inputs (level 1)
       [-vv]                   Show tool inputs + outputs + reasoning (level 2)

  Verbosity can also be set via env: RALPH_VERBOSE=1 ./ralph-harness.sh run
  stop                       Kill all agents
  status                     Show agents, tasks, cost (one-shot)
  dashboard [logs]           Live-updating progress dashboard (run in 2nd terminal)
                             Pass "logs" to also show last activity per agent
  logs [AgentName]           Tail logs
  report                     Print completion report

Environment:
  RALPH_AGENTS               Comma-separated names (default: WoW roster)
  CLAUDE_MODEL               Default: sonnet
  CLAUDE_FALLBACK            Default: haiku

  done [--pr] [--base main]   Stop agents, generate report, optionally open PR

Flow:
  ./ralph-harness.sh init --repo ~/my-project "Add JWT auth to the API"
  ./ralph-harness.sh plan
  ./ralph-harness.sh task-review
  ./ralph-harness.sh run --agents 4 --budget 15
  ./ralph-harness.sh done --pr

Task dependency format in TASKS.md:
  ## implement_routes
  depends: scaffold_project
  Implement the API routes.

  ## write_tests
  depends: implement_routes, implement_auth
  Write the full test suite.
HELP
      ;;
    *) die "Unknown command: $cmd. Run '$0 help'" ;;
  esac
}

main "$@"
