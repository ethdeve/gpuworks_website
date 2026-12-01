#!/bin/sh
# Mirror the newest enterprise-edition packages built by gpuworks-ee CI.
#
# Reads the last 20 master pipelines of the gpuworks-ee project and takes the
# newest one in which both upgrade-package jobs
# (ee-package-upgrade-linux-{amd64,arm64}) succeeded; the cluster-package job
# (ee-package-cluster-linux-amd64) of that pipeline is included when it
# succeeded too. Every archive is checked against the SHA256SUMS of its job
# before a stage directory is renamed into public/downloads/ee/<release>/, so
# a release directory that exists is complete. The newest KEEP (default 3)
# release directories are kept.
#
# Writes public/data/ee.json. On any failure the previous file stays in place.
set -eu

: "${GITLAB_URL:?GITLAB_URL is required}"
: "${GITLAB_TOKEN:?GITLAB_TOKEN is required}"
: "${SITE_ROOT:?SITE_ROOT is required}"

project_path=${GITLAB_EE_PROJECT_PATH:-zstackio%2Fgpuworks-ee}
ref=${GITLAB_EE_REF:-master}
keep=${EE_KEEP:-3}
api_base="${GITLAB_URL%/}/api/v4/projects/${project_path}"
data_dir="$SITE_ROOT/data"
ee_dir="$SITE_ROOT/downloads/ee"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/gpuworks-site-ee.XXXXXX")
trap 'rm -rf "$work_dir"' EXIT INT TERM
curl_config="$work_dir/curl.conf"
umask 077
printf '%s\n' \
  'fail' 'silent' 'show-error' 'retry = 3' 'retry-delay = 2' \
  'connect-timeout = 10' 'max-time = 45' \
  "header = \"PRIVATE-TOKEN: ${GITLAB_TOKEN}\"" > "$curl_config"
umask 022

api_get() {
  curl --config "$curl_config" "$1"
}

mkdir -p "$data_dir" "$ee_dir"

upgrade_jobs='ee-package-upgrade-linux-amd64 ee-package-upgrade-linux-arm64'
cluster_job='ee-package-cluster-linux-amd64'

encoded_ref=$(printf '%s' "$ref" | jq -sRr @uri)
api_get "$api_base/pipelines?ref=$encoded_ref&per_page=20&order_by=id&sort=desc" > "$work_dir/pipelines.json"

found=""
for pipeline_id in $(jq -r '.[].id' "$work_dir/pipelines.json"); do
  api_get "$api_base/pipelines/$pipeline_id/jobs?per_page=100" > "$work_dir/jobs.json"
  found=$(jq -r --arg names "$upgrade_jobs" --arg cluster "$cluster_job" --argjson id "$pipeline_id" \
    --slurpfile pipelines "$work_dir/pipelines.json" '
    ([.[] | select(.status == "success")] | map({key: .name, value: .id}) | from_entries) as $ok
    | ($names | split(" ")) as $want
    | ($pipelines[0][] | select(.id == $id)) as $p
    | if all($want[]; $ok[.] != null) then
        [$p.id, $p.sha, $p.web_url, ($want | map($ok[.] | tostring) | join(" ")), (($ok[$cluster] // "") | tostring)] | @tsv
      else empty end
  ' "$work_dir/jobs.json")
  [ -n "$found" ] && break
done

if [ -z "$found" ]; then
  echo "no gpuworks-ee pipeline on $ref has both upgrade packages; keeping the current enterprise packages" >&2
  exit 0
fi

pipeline_id=$(printf '%s\n' "$found" | cut -f1)
pipeline_sha=$(printf '%s\n' "$found" | cut -f2)
pipeline_url=$(printf '%s\n' "$found" | cut -f3)
job_list=$(printf '%s\n' "$found" | cut -f4)
cluster_id=$(printf '%s\n' "$found" | cut -f5)
all_jobs="$job_list${cluster_id:+ $cluster_id}"

# Already mirrored: the same jobs fill the newest release directory.
if [ -f "$data_dir/ee.json" ] &&
  [ "$(jq -r '.latest.job_list // [] | map(tostring) | join(" ")' "$data_dir/ee.json" 2>/dev/null)" = "$all_jobs" ]; then
  exit 0
fi

fetch_job() {
  job=$1
  job_dir="$work_dir/job-$job"
  curl --config "$curl_config" --max-time 900 "$api_base/jobs/$job/artifacts" > "$job_dir.zip"
  if unzip -Z1 "$job_dir.zip" | grep -Eq '(^/|(^|/)\.\.?(/|$))'; then
    echo "unsafe path in enterprise artifact from job $job" >&2
    exit 2
  fi
  mkdir -p "$job_dir"
  unzip -qo "$job_dir.zip" -d "$job_dir" </dev/null
}

safe_name() {
  case "$1" in
    ""|*/*|*".."*) echo "unsafe artifact filename: $1" >&2; exit 2 ;;
  esac
  printf '%s\n' "$1" | grep -Eq '^gpuworks-ee(-cluster)?-[A-Za-z0-9._+-]+-linux-(amd64|arm64)\.tar\.gz$' ||
    { echo "unexpected enterprise archive name: $1" >&2; exit 2; }
}

stage="$work_dir/stage"
mkdir -p "$stage"
: > "$stage/SHA256SUMS"
: > "$work_dir/files.jsonl"

# Upgrade packages: dist/release.json and dist/SHA256SUMS per job.
set --
for job in $job_list; do
  fetch_job "$job"
  dist="$work_dir/job-$job/dist"
  test -f "$dist/release.json"
  test -f "$dist/SHA256SUMS"
  job_commit=$(jq -r '.commit' "$dist/release.json")
  case "$pipeline_sha" in
    "$job_commit"*) ;;
    *) echo "enterprise artifact of job $job is from $job_commit, not $pipeline_sha" >&2; exit 2 ;;
  esac
  for name in $(jq -r '.files[].name' "$dist/release.json"); do
    safe_name "$name"
    grep -E "^[0-9a-f]{64}  $name\$" "$dist/SHA256SUMS" >> "$stage/SHA256SUMS"
    cp "$dist/$name" "$stage/$name"
  done
  jq -c '.files[] | {kind: "upgrade", name, os, arch: (.goarch // .arch), size, sha256}' "$dist/release.json" >> "$work_dir/files.jsonl"
  set -- "$@" "$dist/release.json"
done
jq -s 'if (map(.release_id) | unique | length) != 1 then error("release ids differ across jobs") else .[0] end' "$@" > "$work_dir/release.json"
release_id=$(jq -r '.release_id' "$work_dir/release.json")
printf '%s\n' "$release_id" | grep -Eq '^[A-Za-z0-9._+-]+$' || { echo "unexpected release id: $release_id" >&2; exit 2; }

# Cluster package: the archive, its .sha256 and cluster-package.json.
cluster_meta=null
if [ -n "$cluster_id" ]; then
  fetch_job "$cluster_id"
  dist="$work_dir/job-$cluster_id/dist"
  test -f "$dist/cluster-package.json"
  jq -e --arg r "$release_id" '.kind == "release" and .release == $r' "$dist/cluster-package.json" >/dev/null ||
    { echo "cluster package of job $cluster_id is not the release build of $release_id" >&2; exit 2; }
  name="gpuworks-ee-cluster-$release_id-linux-amd64.tar.gz"
  safe_name "$name"
  test -f "$dist/$name"
  test -f "$dist/$name.sha256"
  sha=$(awk '{print $1; exit}' "$dist/$name.sha256")
  printf '%s  %s\n' "$sha" "$name" >> "$stage/SHA256SUMS"
  cp "$dist/$name" "$stage/$name"
  cp "$dist/cluster-package.json" "$stage/cluster-package.json"
  jq -nc --arg name "$name" --arg sha "$sha" --argjson size "$(stat -c %s "$stage/$name")" \
    '{kind: "cluster", name: $name, os: "linux", arch: "amd64", size: $size, sha256: $sha}' >> "$work_dir/files.jsonl"
  cluster_meta=$(jq -c '{helper_protocol, oss_commit, ee_commit}' "$dist/cluster-package.json")
fi

(cd "$stage" && sha256sum -c --quiet SHA256SUMS)
# Sizes from the files on disk, not the manifests.
jq -s '.' "$work_dir/files.jsonl" > "$work_dir/files.json"

target="$ee_dir/$release_id"
chmod 0644 "$stage"/*
chmod 0755 "$stage"
rm -rf "$target"
mv "$stage" "$target"
echo "mirrored gpuworks-ee $release_id from pipeline $pipeline_id jobs $all_jobs"

# Keep the newest $keep release directories.
ls -1dt "$ee_dir"/*/ 2>/dev/null | tail -n +"$((keep + 1))" | while IFS= read -r old; do
  rm -rf "$old"
  echo "pruned $old"
done

generated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
jq -n \
  --arg generated_at "$generated_at" \
  --arg release_id "$release_id" \
  --arg pipeline_url "$pipeline_url" \
  --argjson pipeline_id "$pipeline_id" \
  --arg job_list "$all_jobs" \
  --argjson cluster "$cluster_meta" \
  --slurpfile release "$work_dir/release.json" \
  --slurpfile files "$work_dir/files.json" '
  {
    generated_at: $generated_at,
    latest: {
      release_id: $release_id,
      channel: ($release[0].channel // "nightly"),
      commit: $release[0].commit,
      build_at: $release[0].build_at,
      pipeline_id: $pipeline_id,
      pipeline_url: $pipeline_url,
      job_list: ($job_list | split(" ") | map(tonumber)),
      cluster: $cluster,
      directory: ("/downloads/ee/" + $release_id + "/"),
      checksums: ("/downloads/ee/" + $release_id + "/SHA256SUMS"),
      files: ($files[0] | sort_by((if .kind == "upgrade" then 0 else 1 end) * 10 + ({"amd64": 0, "arm64": 1}[.arch])))
    }
  }' > "$work_dir/ee.json"
install -m 0644 "$work_dir/ee.json" "$data_dir/ee.json.new"
mv "$data_dir/ee.json.new" "$data_dir/ee.json"
