#!/usr/bin/env bash
# Deploys SwiftDrop to Kubernetes. Needs kubectl, helm and infra/compose/.env (from scripts/dev-keys.sh).
#   scripts/k8s-up.sh                   Docker Desktop's cluster (Settings > Kubernetes > Enable), http://localhost
#   scripts/k8s-up.sh --down            remove it from Docker Desktop (keeps the database volume)
#   scripts/k8s-up.sh --cloud <domain>  the cluster kubectl currently points at (for example GKE), on https://<domain>.
#       Needs REGISTRY (where the cluster pulls images from) and LB_IP (a reserved public IP that <domain>
#       and *.<domain> resolve to). See "Host it on a cloud cluster" in the README.
set -euo pipefail
cd "$(dirname "$0")/.."
compose=(docker compose -f infra/compose/docker-compose.yml)

if [[ "${1:-}" == "--down" ]]; then
  kubectl config use-context docker-desktop >/dev/null
  helm uninstall swiftdrop -n swiftdrop
  exit 0
fi

domain=""
traefik_args=()
chart_args=()
if [[ "${1:-}" == "--cloud" ]]; then
  domain=${2:?usage: scripts/k8s-up.sh --cloud <domain>}
  : "${REGISTRY:?set REGISTRY, for example asia-south1-docker.pkg.dev/<project>/swiftdrop}"
  : "${LB_IP:?set LB_IP to the reserved public IP}"
  echo "Deploying to $(kubectl config current-context) on https://$domain"
else
  kubectl config use-context docker-desktop >/dev/null
fi

# Same images as Compose. Docker Desktop's cluster uses them from the local image store; a cloud
# cluster pulls them from REGISTRY, tagged with the commit so every deploy is traceable.
"${compose[@]}" build
if [[ -n "$domain" ]]; then
  tag=$(git describe --always --dirty)
  for image in $("${compose[@]}" config --images | grep '^swiftdrop-'); do
    docker tag "$image" "$REGISTRY/$image:$tag"
    docker push -q "$REGISTRY/$image:$tag"
  done
  traefik_args=(-f infra/helm/traefik-cloud.yaml --set "service.spec.loadBalancerIP=$LB_IP")
  chart_args=(--set "domain=$domain" --set "image.prefix=$REGISTRY/swiftdrop-" --set "image.tag=$tag")
fi

# Ingress controller. On Docker Desktop its LoadBalancer is published on localhost:80; on a cloud
# cluster it takes LB_IP and gets Let's Encrypt certificates (infra/helm/traefik-cloud.yaml).
helm repo add traefik https://traefik.github.io/charts >/dev/null 2>&1 || true
helm repo update traefik >/dev/null
helm upgrade --install traefik traefik/traefik --version 42.4.1 -n traefik --create-namespace --wait \
  "${traefik_args[@]}"

first_install=true
helm status swiftdrop -n swiftdrop >/dev/null 2>&1 && first_install=false

helm upgrade --install swiftdrop infra/helm/swiftdrop -n swiftdrop --create-namespace \
  --set-file dotenv=infra/compose/.env --wait --timeout 15m "${chart_args[@]}"

url=http://localhost
if [[ -n "$domain" ]]; then
  url="https://$domain"
  # Let's Encrypt usually issues the certificate within a minute of the Ingress appearing
  for _ in $(seq 60); do curl -sf -o /dev/null "$url/" && break; sleep 5; done
fi

# Demo parcels, once, on a fresh database (the Ingress sends /api to the gateway)
if $first_install; then GATEWAY_URL=$url node scripts/seed-demo.mjs; fi

kubectl -n swiftdrop get pods
echo "SwiftDrop is up at $url"
