#!/usr/bin/env bash
# 실험용 앱 이미지를 빌드해 ECR에 올린다. 태그 = 커밋 짧은 sha.
#
#   ~/lab/build-images.sh <git-ref>...
#   ~/lab/build-images.sh main 85a05c7 e6d1505     # after(HEAD), T3-b before, T4 교차 확인
#
# 커밋마다 git worktree를 만들어 bootJar를 빌드하고 ~/lab/Dockerfile.lab(Temurin 21 JRE)에 얹는다.
# 같은 sha의 이미지가 ECR에 이미 있으면 건너뛴다.
set -euo pipefail
# shellcheck disable=SC1090
. ~/lab/bench.env.aws

REPO=~/todongsan
WT=~/worktrees
SERVICES="market-service member-point-service"

[ $# -gt 0 ] || { sed -n '2,8p' "$0"; exit 1; }

git -C "$REPO" fetch --quiet origin
mkdir -p "$WT"

resolve() { # 원격 브랜치를 먼저, 없으면 태그·커밋으로
  git -C "$REPO" rev-parse --short=7 "origin/$1^{commit}" 2>/dev/null \
    || git -C "$REPO" rev-parse --short=7 "$1^{commit}"
}

for ref in "$@"; do
  sha="$(resolve "$ref")"
  dir="$WT/$sha"
  [ -d "$dir" ] || git -C "$REPO" worktree add --quiet --detach "$dir" "$sha"
  for svc in $SERVICES; do
    repo_name="todongsan-bench/$svc"
    image="$ECR_REGISTRY/$repo_name:$sha"
    if aws ecr describe-images --region "$AWS_REGION" --repository-name "$repo_name" \
         --image-ids imageTag="$sha" > /dev/null 2>&1; then
      echo "skip   $image (already in ECR)"
      continue
    fi
    echo "build  $svc @ $sha ($ref)"
    (cd "$dir/$svc" && ./gradlew bootJar -q --no-daemon)
    jar="$(ls "$dir/$svc/build/libs/"*.jar | grep -v -- '-plain' | head -1)"
    ctx="$(mktemp -d)"
    cp "$jar" "$ctx/app.jar"
    cp ~/lab/Dockerfile.lab "$ctx/Dockerfile"
    docker build --quiet -t "$image" "$ctx" > /dev/null
    rm -rf "$ctx"
    aws ecr get-login-password --region "$AWS_REGION" \
      | docker login --username AWS --password-stdin "$ECR_REGISTRY" > /dev/null
    docker push --quiet "$image" > /dev/null
    echo "pushed $image"
  done
done
