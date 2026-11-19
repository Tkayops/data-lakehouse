#!/bin/sh
# Builds the production overlay with kustomize and checks every resource against its schema with kubeconform:
# Kubernetes' own, and the operators' CRDs at the pinned versions (CloudNativePG 1.30.1, Barman Cloud plugin
# 0.15.1, Strimzi 1.3.1, External Secrets 2.14.0, Keycloak operator 26.8.2), strict (an unknown field fails).
# Both tools run as containers on read-only mounts; kustomize without network, kubeconform fetching Kubernetes'
# schemas (yannh/kubernetes-json-schema).
#   sh deploy/kubernetes/validate.sh
set -eu
cd "$(dirname "$0")"
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-default}"
KUSTOMIZE=registry.k8s.io/kustomize/kustomize:v5.8.3
KUBECONFORM=ghcr.io/yannh/kubeconform:v0.8.0
K8S_VERSION=1.34.0
work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT
mkdir -p "$work/crds" "$work/schemas"
for url in \
  https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/v1.30.1/releases/cnpg-1.30.1.yaml \
  https://github.com/cloudnative-pg/plugin-barman-cloud/releases/download/v0.15.1/manifest.yaml \
  https://github.com/strimzi/strimzi-kafka-operator/releases/download/1.3.1/strimzi-crds-1.3.1.yaml \
  https://raw.githubusercontent.com/external-secrets/external-secrets/v2.14.0/deploy/crds/bundle.yaml \
  https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/26.8.2/kubernetes/keycloaks.k8s.keycloak.org-v1.yml \
  https://raw.githubusercontent.com/keycloak/keycloak-k8s-resources/26.8.2/kubernetes/keycloakrealmimports.k8s.keycloak.org-v1.yml
do
  curl -fsSL -o "$work/crds/$(echo "$url" | tr '/:' '__')" "$url"
done
# CRD -> JSON schema, one per kind and version (what kubeconform's openapi2jsonschema does), strict.
python3 - "$work/crds" "$work/schemas" <<'PY'
import json, os, sys, yaml
src, out = sys.argv[1:]
def strict(s):
    if isinstance(s, dict):
        if s.get("type") == "object" and "properties" in s and "additionalProperties" not in s \
           and not s.get("x-kubernetes-preserve-unknown-fields"):
            s["additionalProperties"] = False
        for v in s.values():
            strict(v)
    elif isinstance(s, list):
        for v in s:
            strict(v)
    return s
n = 0
for f in os.listdir(src):
    for doc in yaml.safe_load_all(open(os.path.join(src, f))):
        if not doc or doc.get("kind") != "CustomResourceDefinition":
            continue
        group, kind = doc["spec"]["group"], doc["spec"]["names"]["kind"].lower()
        for v in doc["spec"]["versions"]:
            schema = v["schema"]["openAPIV3Schema"]
            schema.setdefault("properties", {})       # some CRDs leave these out of the root
            for k in ("apiVersion", "kind"):
                schema["properties"].setdefault(k, {"type": "string"})
            schema["properties"].setdefault("metadata", {"type": "object"})
            schema = strict(schema)
            os.makedirs(os.path.join(out, group), exist_ok=True)
            json.dump(schema, open(os.path.join(out, group, f"{kind}_{v['name']}.json"), "w"))
            n += 1
print(f"validate: {n} CRD schemas")
PY
docker pull -q $KUSTOMIZE >/dev/null
docker run --rm --network none -v "$PWD:/k:ro" $KUSTOMIZE build /k/overlays/production > "$work/all.yaml"
echo "validate: $(grep -c '^kind:' "$work/all.yaml") resources built"
docker pull -q $KUBECONFORM >/dev/null
docker run --rm -v "$work:/w:ro" $KUBECONFORM -strict -summary -kubernetes-version $K8S_VERSION \
  -schema-location default -schema-location '/w/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
  /w/all.yaml
