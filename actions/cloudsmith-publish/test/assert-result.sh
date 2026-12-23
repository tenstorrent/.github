#!/usr/bin/env bash
# Test helper for .github/workflows/cloudsmith-publish-test.yml. Not used by the action.
# Fails unless the action step has the expected outcome, stopped in the
# expected step (output failed-step), and published nothing (output
# published is []).
#
# Reads: OUTCOME EXPECT_OUTCOME FAILED_STEP EXPECT_STEP PUBLISHED
set -euo pipefail

status=0
if [ "${OUTCOME:-}" != "${EXPECT_OUTCOME:?EXPECT_OUTCOME is not set}" ]; then
  echo "::error::expected outcome '$EXPECT_OUTCOME', got '${OUTCOME:-}'"
  status=1
fi
if [ "${FAILED_STEP:-}" != "${EXPECT_STEP:?EXPECT_STEP is not set}" ]; then
  echo "::error::expected failed-step '$EXPECT_STEP', got '${FAILED_STEP:-}'"
  status=1
fi
if [ "${PUBLISHED:-}" != "[]" ]; then
  echo "::error::expected published '[]', got '${PUBLISHED:-}'"
  status=1
fi
[ "$status" -ne 0 ] || echo "OK: outcome $OUTCOME, failed-step '$FAILED_STEP', published []."
exit "$status"
