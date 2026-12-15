#!/usr/bin/env bash
# Imprime o namespace do Object Storage da tenancy, para o backend `oci` do
# root.hcl (que exige `namespace` literal: o backend nao le de variavel de
# ambiente). O repositorio e publico, entao o valor nao entra no git.
#
# Ordem:
#   1. OCI_OBJECTSTORAGE_NAMESPACE, se definido;
#   2. cache local (~/.cache/infra-iac/oci-objectstorage-namespace). O namespace
#      e imutavel por tenancy, e o run_cmd roda uma vez por unit;
#   3. `oci os ns get`, com a mesma autenticacao do Terraform: instance principal
#      quando OCI_TERRAFORM_AUTH=InstancePrincipal (mercurio), senao a API key
#      do profile local (dono). Sem `oci` no PATH, usa `uvx --from oci-cli`.
#
# GetNamespace sem compartment nao exige permissao IAM. So o namespace vai ao
# stdout; erro vai ao stderr e sai != 0, para o Terragrunt parar.
set -euo pipefail

valid() { [[ "$1" =~ ^[a-z0-9]{1,64}$ ]]; }

if [[ -n "${OCI_OBJECTSTORAGE_NAMESPACE:-}" ]]; then
  valid "$OCI_OBJECTSTORAGE_NAMESPACE" || { echo "OCI_OBJECTSTORAGE_NAMESPACE invalido" >&2; exit 1; }
  printf '%s' "$OCI_OBJECTSTORAGE_NAMESPACE"
  exit 0
fi

cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/infra-iac"
cache="$cache_dir/oci-objectstorage-namespace"
if [[ -s "$cache" ]]; then
  ns="$(tr -d '[:space:]' <"$cache")"
  if valid "$ns"; then
    printf '%s' "$ns"
    exit 0
  fi
fi

auth_args=()
if [[ "${OCI_TERRAFORM_AUTH:-APIKey}" == "InstancePrincipal" ]]; then
  auth_args=(--auth instance_principal)
fi

if command -v oci >/dev/null 2>&1; then
  oci_cmd=(oci)
elif command -v uvx >/dev/null 2>&1; then
  oci_cmd=(uvx -q --from "oci-cli==3.98.0" oci)
else
  echo "oci-objectstorage-namespace: sem 'oci' nem 'uvx' no PATH; defina OCI_OBJECTSTORAGE_NAMESPACE" >&2
  exit 1
fi

ns="$(OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True "${oci_cmd[@]}" "${auth_args[@]}" \
  --region us-ashburn-1 os ns get --query data --raw-output)"
ns="$(printf '%s' "$ns" | tr -d '[:space:]')"
valid "$ns" || { echo "oci-objectstorage-namespace: resposta invalida de 'oci os ns get'" >&2; exit 1; }

mkdir -p "$cache_dir"
umask 077
printf '%s\n' "$ns" >"$cache.tmp.$$" && mv -f "$cache.tmp.$$" "$cache"
printf '%s' "$ns"
