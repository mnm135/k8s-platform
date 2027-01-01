#!/usr/bin/env bash
# Copies IMAGE@DIGEST from GHCR to REGISTRY/ECR_REPOSITORY:TAG, unless the tag is already there.

set -euo pipefail

: "${IMAGE:?}" "${DIGEST:?}" "${REGISTRY:?}" "${ECR_REPOSITORY:?}" "${TAG:?}"

if [[ ! "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]]; then
  echo "::error::Unexpected digest '${DIGEST}'."
  exit 1
fi

ecr_digest() {
  aws ecr describe-images --repository-name "$ECR_REPOSITORY" --image-ids "imageTag=${TAG}" \
    --query 'imageDetails[0].imageDigest' --output text
}

if out=$(ecr_digest 2>&1); then
  echo "${ECR_REPOSITORY}:${TAG} already exists, skipping the copy."
elif grep -qF ImageNotFoundException <<<"$out"; then
  # The same digest in ECR: without the flag a single-platform image would get an index around it.
  docker buildx imagetools create --prefer-index=false --tag "${REGISTRY}/${ECR_REPOSITORY}:${TAG}" "${IMAGE}@${DIGEST}"
  out=$(ecr_digest)
else
  echo "$out"
  echo "::error::Cannot tell whether ${ECR_REPOSITORY}:${TAG} exists; run the job again."
  exit 1
fi

if [ "$out" != "$DIGEST" ]; then
  echo "::error::${ECR_REPOSITORY}:${TAG} is ${out} in ECR but ${DIGEST} in GHCR."
  exit 1
fi
echo "${ECR_REPOSITORY}:${TAG}@${DIGEST}"
