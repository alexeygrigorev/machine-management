#!/bin/sh
# ACTIONS_RUNNER_HOOK_JOB_COMPLETED wrapper (the runner only runs .sh/.ps1 hooks).
# Cleans only the finishing job's own runner _work; never fails the job.
/usr/bin/python3 /usr/local/sbin/gha-runner-job-cleanup.py || echo "::warning::gha-job-cleanup exited $?"
exit 0
