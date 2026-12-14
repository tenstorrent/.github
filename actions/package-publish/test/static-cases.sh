#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016,SC2329 # ok never fails; backticks are Markdown; some functions run by name.
# Test helper for .github/workflows/package-publish-test.yml. Not used by the action.
# Static checks of action.yml, the scripts and the Cycode lock file:
#   - no expression in a description or in a run text of action.yml (values
#     go to scripts through step env only);
#   - every variable that a step's script reads is set in that step's env,
#     or is a runner variable (GITHUB_*, RUNNER_*, ACTIONS_*): a job
#     variable cannot change the action;
#   - no script writes GITHUB_ENV or GITHUB_PATH, and none uses 'set -x';
#   - every curl call starts with -q;
#   - cycode-requirements.txt pins cycode 3.28.3 with its wheel hash, and
#     every requirement has a hash.
# Needs ruby (on GitHub-hosted Ubuntu runners).
set -euo pipefail
# shellcheck source=helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

rc=0
log="$(ruby -ryaml - "$action" <<'RUBY' 2>&1
Encoding.default_external = 'UTF-8'
dir = ARGV[0]
action = YAML.safe_load(File.read(File.join(dir, 'action.yml')))
errors = []
expr = '$' + '{{'
texts = [action['description']] + action['inputs'].values.map { |i| i['description'] } +
        action['outputs'].values.map { |o| o['description'] }
texts.each { |t| errors << "a description has an expression: #{t[0, 60]}" if t.to_s.include?(expr) }
# Runner variables, and variables that bash itself sets.
runner = /\A((GITHUB|RUNNER|ACTIONS)_|(BASH_SOURCE|PIPESTATUS|PATH)\z)/
lib = File.read(File.join(dir, 'lib.sh'))
# load_plan in lib.sh reads WORK_DIR: count it only for scripts that call it.
lib_without_plan = lib.sub(/^load_plan\(\) \{.*?^\}/m, '')
action['runs']['steps'].each do |step|
  run = step['run'].to_s
  errors << "step '#{step['name']}': run text has an expression" if run.include?(expr)
  script = run[%r{\$GITHUB_ACTION_PATH/([\w-]+\.sh)}, 1]
  next unless script

  own = File.read(File.join(dir, script))
  text = own + (own.include?('load_plan') ? lib : lib_without_plan)
  assigned = text.scan(/\b([A-Z][A-Z0-9_]*)=/).flatten
  reads = text.scan(/\$\{?([A-Z][A-Z0-9_]*)/).flatten.uniq
  missing = reads.grep_v(runner) - assigned - (step['env'] || {}).keys
  missing.each { |v| errors << "step '#{step['name']}': #{script} reads #{v}, which the step env does not set" }
end
if errors.empty?
  puts 'static: action.yml ok'
else
  puts errors
  exit 1
end
RUBY
)" || rc=$?
expect_rc "action.yml" 0
expect_has "action.yml" "static: action.yml ok"

scripts=("$action"/*.sh)
log="$(grep -n 'GITHUB_ENV\|GITHUB_PATH' "${scripts[@]}" | grep -v ':[0-9]*:[[:space:]]*#' || true)"
[ -z "$log" ] && ok || bad "a script writes GITHUB_ENV or GITHUB_PATH"
log="$(grep -n '^[[:space:]]*set -[a-z]*x' "${scripts[@]}" || true)"
[ -z "$log" ] && ok || bad "a script uses set -x"
log="$(grep -nE 'curl -[^q]|curl -q[^ ]' "${scripts[@]}" | grep -v ':[0-9]*:[[:space:]]*#' || true)"
[ -z "$log" ] && ok || bad "a curl call does not start with -q"

lock="$action/cycode-requirements.txt"
log="$(cat "$lock")"
expect_has "lock" "cycode==3.28.3 \\"
expect_has "lock" "--hash=sha256:c7e04a98c53649b6a68a6b1bc229535ebab95ae3b707e550bb034755d9ff6a25"
log="$(awk '/^[a-z]/ { if (req && !hash) print req; req = $1; hash = 0 } /--hash=sha256:[0-9a-f]{64}/ { hash = 1 } END { if (req && !hash) print req }' "$lock")"
[ -z "$log" ] && ok || bad "a requirement has no hash"

finish
