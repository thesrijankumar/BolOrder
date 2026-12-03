#!/usr/bin/env bash
# ssm-run.sh <instance-id> <command...>
#
# Runs in the Jenkins job. Sends a shell command to an EC2 instance through AWS
# Systems Manager (no SSH keys or open port 22 needed), waits for it to finish,
# prints its output, and exits non-zero if the remote command failed.

set -euo pipefail

IID="${1:?usage: ssm-run.sh <instance-id> <command...>}"
shift
CMD="$*"

PARAMS="$(jq -n --arg c "$CMD" '{commands: [$c]}')"

CMD_ID="$(aws ssm send-command \
  --instance-ids "$IID" \
  --document-name AWS-RunShellScript \
  --comment "Jenkins ${BUILD_TAG:-manual}" \
  --parameters "$PARAMS" \
  --query 'Command.CommandId' --output text)"

echo "SSM command ${CMD_ID} on ${IID}: ${CMD}"

STATUS="Pending"
for _ in $(seq 1 120); do            # up to ~20 minutes
  STATUS="$(aws ssm get-command-invocation \
    --command-id "$CMD_ID" --instance-id "$IID" \
    --query 'Status' --output text 2>/dev/null || echo Pending)"
  case "$STATUS" in
    Success|Failed|Cancelled|TimedOut) break ;;
  esac
  sleep 10
done

aws ssm get-command-invocation \
  --command-id "$CMD_ID" --instance-id "$IID" \
  --query '[StandardOutputContent,StandardErrorContent]' --output text || true

if [ "$STATUS" != "Success" ]; then
  echo "Remote command finished with status: ${STATUS}"
  exit 1
fi
