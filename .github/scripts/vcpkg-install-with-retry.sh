#!/usr/bin/env bash
set -euo pipefail

export GIT_HTTP_LOW_SPEED_LIMIT=1000
export GIT_HTTP_LOW_SPEED_TIME=30

max_attempts=4
attempt=1

while true; do
  echo "=== [vcpkg-retry] Attempt ${attempt}/${max_attempts}: $* ==="
  if "$@"; then
    exit 0
  fi

  if [ "${attempt}" -ge "${max_attempts}" ]; then
    break
  fi

  if [ -n "${VCPKG_ROOT:-}" ] && [ -d "${VCPKG_ROOT}/downloads/git-tmp" ]; then
    echo "Cleaning stale ${VCPKG_ROOT}/downloads/git-tmp before retry..."
    rm -rf "${VCPKG_ROOT}/downloads/git-tmp" || true
  fi

  delay=$((attempt * 15))
  echo "vcpkg command failed on attempt ${attempt}/${max_attempts}; retrying in ${delay}s..."
  python3 -c "import time; time.sleep(${delay})" 2>/dev/null \
    || python -c "import time; time.sleep(${delay})" 2>/dev/null \
    || perl -e "select(undef,undef,undef,${delay})"
  attempt=$((attempt + 1))
done

echo "::stop-commands::vcpkglogs9f8a7b"
if [ -n "${VCPKG_ROOT:-}" ] && [ -d "${VCPKG_ROOT}/buildtrees" ]; then
  find "${VCPKG_ROOT}/buildtrees" -maxdepth 2 \( -name "*-err.log" -o -name "stdout-*.log" \) | sort | while read -r log_file; do
    if [ -s "${log_file}" ]; then
      echo "${log_file}:"
      echo "======"
      tail -n 200 "${log_file}"
      echo "======"
      echo ""
    fi
  done
fi
echo "::vcpkglogs9f8a7b::"
echo "::error::vcpkg dependencies installation failed after ${max_attempts} attempts"
exit 1
