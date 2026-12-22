# Test helper for workflows/tests/org-member-check/cases.sh. Not used by the
# workflow.
#
# Reads a copy of .github/workflows/org-member-check.yml and writes its parts
# as plain files, so that the tests run the same shell code as the workflow:
#   inputs             name<TAB>default, one line per workflow_call input
#   env.workflow       KEY<TAB>VALUE of the top-level env:
#   env.job            KEY<TAB>VALUE of the env: of the job
#   job-outputs        name<TAB>expression
#   steps              one step key per line, in order (the id, else step<N>)
#   step.<key>.run     the run: script
#   step.<key>.env     KEY<TAB>VALUE of the env: of the step
#   step.<key>.with    KEY<TAB>VALUE of the with: of the step
#   step.<key>.if      the if: condition
#   step.<key>.uses    the uses: value
#   step.<key>.shell   the shell: value
#   step.<key>.keys    the keys of the step, one per line, sorted
#   top-keys           the top-level keys, one per line, sorted
#   job-keys           the keys of the job, one per line, sorted
#   job-permissions    KEY<TAB>VALUE of the permissions: of the job
# Usage: ruby extract-steps.rb <workflow file> <output folder>
require "yaml"

src, out = ARGV
abort "usage: ruby extract-steps.rb <workflow file> <output folder>" unless src && out

doc = YAML.safe_load(File.read(src))
# YAML 1.1 reads the key `on` as true.
on = doc["on"] || doc[true] || abort("no on: key")
call = on.is_a?(Hash) ? on["workflow_call"] : nil
abort "not a workflow_call workflow" unless call.is_a?(Hash)

jobs = doc["jobs"] || abort("no jobs")
abort "expected one job, found #{jobs.keys.join(', ')}" unless jobs.keys == ["check"]
job = jobs["check"]

def tsv(path, map)
  lines = (map || {}).map do |k, v|
    v = v.to_s
    abort "#{path}: tab or newline in #{k}" if "#{k}#{v}".match?(/[\t\n]/)
    "#{k}\t#{v}\n"
  end
  File.write(path, lines.join)
end

inputs = (call["inputs"] || {}).map { |name, spec| [name, (spec || {})["default"]] }
tsv(File.join(out, "inputs"), inputs)
tsv(File.join(out, "env.workflow"), doc["env"])
tsv(File.join(out, "env.job"), job["env"])
tsv(File.join(out, "job-outputs"), job["outputs"])
abort "job permissions: is not a map" unless job["permissions"].is_a?(Hash)
tsv(File.join(out, "job-permissions"), job["permissions"])

def keys_file(path, map)
  File.write(path, map.keys.map { |k| k == true ? "on" : k.to_s }.sort.map { |k| "#{k}\n" }.join)
end
keys_file(File.join(out, "top-keys"), doc)
keys_file(File.join(out, "job-keys"), job)

keys = []
job["steps"].each_with_index do |step, i|
  key = step["id"] || "step#{i}"
  keys << key
  base = File.join(out, "step.#{key}")
  File.write("#{base}.run", step["run"]) if step["run"]
  tsv("#{base}.env", step["env"])
  tsv("#{base}.with", step["with"])
  File.write("#{base}.if", step["if"].to_s)
  File.write("#{base}.uses", step["uses"].to_s)
  File.write("#{base}.shell", step["shell"].to_s)
  keys_file("#{base}.keys", step)
end
File.write(File.join(out, "steps"), keys.map { |k| "#{k}\n" }.join)
