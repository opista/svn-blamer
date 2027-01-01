# Read-only. Never fetch PR code, artifacts or caches into this job.
require "json"
require "yaml"
require "open3"

REPO = ENV.fetch("GITHUB_REPOSITORY")
def api(path)
  data, status = Open3.capture2("gh", "api", "repos/#{REPO}/#{path}")
  abort "GitHub request failed" unless status.success?
  JSON.parse(data)
end

def skip(reason)
  puts "Manual review: #{reason}"
  exit 0
end

run = api("actions/runs/#{Integer(ENV.fetch('CI_RUN_ID'))}")
sha = run.fetch("head_sha")
branch = run.fetch("head_branch")
skip("unexpected CI source") unless run["event"] == "pull_request" &&
  run["path"] == ".github/workflows/ci.yml" && run.dig("head_repository", "full_name") == REPO &&
  branch.start_with?("dependabot/npm_and_yarn/") && sha.match?(/\A[0-9a-f]{40}\z/)
skip("CI did not pass") unless run["conclusion"] == "success"
# GitHub can remove the association after the PR closes.
linked = run.fetch("pull_requests")
skip("expected one linked PR") unless linked.size == 1
number = Integer(linked.first.fetch("number"))
puts "Checking PR ##{number} at #{sha}"
endpoint = "pulls/#{number}"
pr = api(endpoint)
skip("PR is not an open, single-commit Dependabot update on main") unless
  pr["state"] == "open" && pr["draft"] == false && pr["commits"] == 1 &&
  pr.dig("user", "login") == "dependabot[bot]" && pr.dig("base", "ref") == "main" &&
  pr.dig("head", "repo", "full_name") == REPO && pr.dig("head", "ref") == branch &&
  pr.dig("head", "sha") == sha

latest = api("actions/workflows/ci.yml/runs?event=pull_request&head_sha=#{sha}").fetch("workflow_runs").first
skip("superseded CI run") unless latest && latest["id"] == run["id"] && latest["conclusion"] == "success"

commit = api("commits/#{sha}")
skip("unverified author or signature") unless commit.dig("author", "login") == "dependabot[bot]" &&
  commit.dig("commit", "verification", "verified") == true
files = commit.fetch("files")
skip("unexpected file changes") unless files.size.between?(1, 2) && files.all? { |file|
  file["status"] == "modified" && %w[package.json pnpm-lock.yaml].include?(file["filename"])
}

# Use the signed commit's structured trailer, never the editable PR title or body.
message = commit.dig("commit", "message")
trailer = message.split("\n---\n").last.split("\n...\n", 2)
skip("missing metadata") unless trailer.size == 2 && trailer.first.start_with?("updated-dependencies:\n")
updates = YAML.safe_load(trailer.first).fetch("updated-dependencies")
allowed = %w[version-update:semver-patch version-update:semver-minor]
skip("major or unknown update") unless updates.is_a?(Array) && !updates.empty? &&
  updates.all? { |dep| dep.is_a?(Hash) && allowed.include?(dep["update-type"]) }

# The old merge check itself can make the aggregate state unstable.
# Check conflicts and protected-branch blocks independently of that check.
# Wait for check propagation. Ignore only the old GitHub Actions merge job.
# Never treat another failing check as a successful build.
30.times do
  pr = api(endpoint)
  break if pr["mergeable"] == false || pr["state"] != "open"
  break if pr["mergeable"] && %w[clean unstable].include?(pr["mergeable_state"])
  sleep 3
end
skip("PR changed or is blocked") unless pr["state"] == "open" && pr["draft"] == false &&
  pr.dig("head", "sha") == sha && pr.dig("base", "ref") == "main" &&
  pr["mergeable"] == true && %w[clean unstable].include?(pr["mergeable_state"])

if pr["mergeable_state"] == "unstable"
  checks = api("commits/#{sha}/check-runs?per_page=100")
  skip("incomplete check list") unless checks["total_count"] == checks["check_runs"].size
  checks["check_runs"].each do |check|
    next if check["name"] == "merge" && check.dig("app", "slug") == "github-actions"
    skip("another check did not pass") unless %w[success neutral skipped].include?(check["conclusion"])
  end
  status = api("commits/#{sha}/status")
  skip("commit status did not pass") unless status["total_count"] == 0 || status["state"] == "success"
end

puts "Eligible: PR ##{number}, #{updates.size} updates"
File.open(ENV.fetch("GITHUB_OUTPUT"), "a") do |output|
  output.puts "pr=#{number}", "sha=#{sha}"
end
