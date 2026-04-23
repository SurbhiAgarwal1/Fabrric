#!/usr/bin/env bash
#
# Copyright IBM Corp All Rights Reserved
#
# SPDX-License-Identifier: Apache-2.0
#

# add_peer_remote.sh - Safely onboard a new peer on a remote host
#
# Prerequisites:
#   - Network is already up with existing peers working
#   - CA is running on CA_HOST:CA_PORT
#   - PEER_HOST is reachable from this machine
#   - fabric-ca-client binary available locally
#   - SSH access to PEER_HOST for file transfer

set -euo pipefail

# ─── PARSE ARGS ──────────────────────────────────────────────────────────────
ORG=""
PEER_NAME=""
PEER_HOST=""
PEER_PORT=7051
CA_HOST="localhost"
CA_PORT=7054

while [[ $# -gt 0 ]]; do
  case "$1" in
    --org)        ORG="$2";        shift 2 ;;
    --peer)       PEER_NAME="$2";  shift 2 ;;
    --peer-host)  PEER_HOST="$2";  shift 2 ;;
    --peer-port)  PEER_PORT="$2";  shift 2 ;;
    --ca-host)    CA_HOST="$2";    shift 2 ;;
    --ca-port)    CA_PORT="$2";    shift 2 ;;
    *) echo "Unknown arg: $1"; exit 1 ;;
  esac
done

[[ -z "$ORG" || -z "$PEER_NAME" || -z "$PEER_HOST" ]] && {
  echo "ERROR: --org, --peer, and --peer-host are required"
  exit 1
}

# ─── DERIVED VARIABLES ───────────────────────────────────────────────────────
ORG_DOMAIN="org${ORG}.example.com"
PEER_FQDN="${PEER_NAME}.${ORG_DOMAIN}"
CA_NAME="ca-org${ORG}"

# CRITICAL: Use the EXISTING ca-cert.pem — NEVER regenerate it
CA_CERT_FILE="${PWD}/organizations/fabric-ca/org${ORG}/ca-cert.pem"
ORG_MSP_DIR="${PWD}/organizations/peerOrganizations/${ORG_DOMAIN}"
PEER_MSP_DIR="${ORG_MSP_DIR}/peers/${PEER_FQDN}"

# The cacerts filename fabric-ca-client creates is based on CA address
CA_CERT_FILENAME="$(echo ${CA_HOST} | tr '.' '-')-${CA_PORT}-${CA_NAME}.pem"

# ─── VALIDATION ──────────────────────────────────────────────────────────────
echo "=== Validating prerequisites ==="

if [[ ! -f "$CA_CERT_FILE" ]]; then
  echo "ERROR: CA cert not found at $CA_CERT_FILE"
  echo "  The CA must be running and its cert must exist before adding a peer."
  exit 1
fi

# Verify CA is reachable
if ! fabric-ca-client getcainfo \
    -u "https://admin:adminpw@${CA_HOST}:${CA_PORT}" \
    --caname "${CA_NAME}" \
    --tls.certfiles "${CA_CERT_FILE}" > /dev/null 2>&1; then
  echo "ERROR: Cannot reach CA at ${CA_HOST}:${CA_PORT}"
  exit 1
fi
echo "CA reachable ✓"

# ─── STEP 1: SET CLIENT HOME TO ORG MSP ─────────────────────────────────────
export FABRIC_CA_CLIENT_HOME="${ORG_MSP_DIR}"

if [[ ! -d "${ORG_MSP_DIR}/msp/cacerts" ]]; then
  echo "ERROR: Org MSP not initialized at ${ORG_MSP_DIR}/msp"
  exit 1
fi

# ─── STEP 2: REGISTER THE NEW PEER ───────────────────────────────────────────
echo ""
echo "=== Registering ${PEER_NAME} with CA ==="

if fabric-ca-client identity list \
    --caname "${CA_NAME}" \
    --tls.certfiles "${CA_CERT_FILE}" 2>/dev/null | grep -q "^Name: ${PEER_NAME}$"; then
  echo "Peer ${PEER_NAME} already registered — skipping registration"
else
  fabric-ca-client register \
    --caname "${CA_NAME}" \
    --id.name "${PEER_NAME}" \
    --id.secret "${PEER_NAME}pw" \
    --id.type peer \
    --tls.certfiles "${CA_CERT_FILE}"
  echo "Registered ${PEER_NAME} ✓"
fi

# ─── STEP 3: ENROLL PEER MSP ─────────────────────────────────────────────────
echo ""
echo "=== Enrolling ${PEER_FQDN} MSP ==="

mkdir -p "${PEER_MSP_DIR}/msp"

fabric-ca-client enroll \
  -u "https://${PEER_NAME}:${PEER_NAME}pw@${CA_HOST}:${CA_PORT}" \
  --caname "${CA_NAME}" \
  -M "${PEER_MSP_DIR}/msp" \
  --tls.certfiles "${CA_CERT_FILE}"

# Copy the org-level config.yaml to the peer MSP
cp "${ORG_MSP_DIR}/msp/config.yaml" "${PEER_MSP_DIR}/msp/config.yaml"

# Update config.yaml to match actual filename if necessary
ACTUAL_CACERT=$(ls "${PEER_MSP_DIR}/msp/cacerts/")
if [[ "${ACTUAL_CACERT}" != "${CA_CERT_FILENAME}" ]]; then
  sed -i "s|Certificate: cacerts/.*|Certificate: cacerts/${ACTUAL_CACERT}|g" \
    "${PEER_MSP_DIR}/msp/config.yaml"
  echo "config.yaml updated to match actual cacert: ${ACTUAL_CACERT} ✓"
fi

# ─── STEP 4: ENROLL PEER TLS CERTS ───────────────────────────────────────────
echo ""
echo "=== Enrolling ${PEER_FQDN} TLS certificates ==="

mkdir -p "${PEER_MSP_DIR}/tls"

fabric-ca-client enroll \
  -u "https://${PEER_NAME}:${PEER_NAME}pw@${CA_HOST}:${CA_PORT}" \
  --caname "${CA_NAME}" \
  -M "${PEER_MSP_DIR}/tls" \
  --enrollment.profile tls \
  --csr.hosts "${PEER_FQDN}" \
  --csr.hosts "${PEER_HOST}" \
  --csr.hosts "${PEER_NAME}" \
  --csr.hosts "localhost" \
  --tls.certfiles "${CA_CERT_FILE}"

# Copy TLS files to standard well-known names
TLS_DIR="${PEER_MSP_DIR}/tls"
cp "${TLS_DIR}/tlscacerts/"*  "${TLS_DIR}/ca.crt"
cp "${TLS_DIR}/signcerts/"*   "${TLS_DIR}/server.crt"
cp "${TLS_DIR}/keystore/"*    "${TLS_DIR}/server.key"

echo "TLS enrolled ✓"

# ─── STEP 5: VALIDATE CERT CHAIN ─────────────────────────────────────────────
echo ""
echo "=== Validating certificate chain ==="

EXISTING_PEER_TLS_CA="${ORG_MSP_DIR}/tlsca/tlsca.${ORG_DOMAIN}-cert.pem"

if [[ -f "$EXISTING_PEER_TLS_CA" ]]; then
  if openssl verify -CAfile "${EXISTING_PEER_TLS_CA}" "${TLS_DIR}/server.crt" > /dev/null 2>&1; then
    echo "TLS cert chain valid ✓"
  else
    echo "ERROR: New peer's TLS cert does NOT verify against existing org TLS CA"
    exit 1
  fi
fi

echo ""
echo "=== Onboarding Complete ==="
echo "  Peer FQDN:     ${PEER_FQDN}"
echo "  MSP dir:       ${PEER_MSP_DIR}/msp"
echo "  TLS dir:       ${PEER_MSP_DIR}/tls"
