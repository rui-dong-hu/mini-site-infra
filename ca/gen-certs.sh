#!/usr/bin/env bash
set -euo pipefail
CA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$CA_DIR"

echo "=== 1. Generating Root CA =="
openssl genrsa -out root-ca.key 4096
openssl req -x509 -new -nodes -key root-ca.key -sha256 -days 3650 -out root-ca.crt \
    -subj "/C=CN/ST=Beijing/L=Beijing/O=Enterprise/OU=Infra/CN=Shop Root CA"

echo "=== 2. Generating PoP (Edge) Certificate =="
openssl genrsa -out pop-edge.key 2048
openssl req -new -key pop-edge.key -out pop-edge.csr \
    -subj "/C=CN/ST=Beijing/L=Beijing/O=Enterprise/OU=CDN/CN=www.shop.localhost"

cat > pop-edge.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation, keyEncipherment, dataEncipherment
subjectAltName = @alt_names

[alt_names]
DNS.1 = www.shop.localhost
DNS.2 = shop.localhost
DNS.3 = *.shop.localhost
IP.1 = 127.0.0.1
IP.2 = 0.0.0.0
EOF

openssl x509 -req -in pop-edge.csr -CA root-ca.crt -CAkey root-ca.key -CAcreateserial \
    -out pop-edge.crt -days 730 -sha256 -extfile pop-edge.ext

echo "=== 3. Generating Gateway (mTLS Client & Server) Certificate =="
openssl genrsa -out gateway.key 2048
openssl req -new -key gateway.key -out gateway.csr \
    -subj "/C=CN/ST=Beijing/L=Beijing/O=Enterprise/OU=Gateway/CN=gateway.shop.local"

cat > gateway.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, nonRepudiation, keyEncipherment, dataEncipherment
extendedKeyUsage = serverAuth, clientAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = gateway.shop.local
DNS.2 = *.shop.local
DNS.3 = localhost
IP.1 = 127.0.0.1
EOF

openssl x509 -req -in gateway.csr -CA root-ca.crt -CAkey root-ca.key -CAcreateserial \
    -out gateway.crt -days 730 -sha256 -extfile gateway.ext

echo "=== 4. Generating Client Certificate for PoP -> Gateway mTLS =="
openssl genrsa -out pop-client.key 2048
openssl req -new -key pop-client.key -out pop-client.csr \
    -subj "/C=CN/ST=Beijing/L=Beijing/O=Enterprise/OU=CDN-Edge/CN=pop-edge.shop.local"

cat > pop-client.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = clientAuth
EOF

openssl x509 -req -in pop-client.csr -CA root-ca.crt -CAkey root-ca.key -CAcreateserial \
    -out pop-client.crt -days 730 -sha256 -extfile pop-client.ext

echo "=== 5. Generating Ingress / K8s TLS Certificate =="
openssl genrsa -out ingress.key 2048
openssl req -new -key ingress.key -out ingress.csr \
    -subj "/C=CN/ST=Beijing/L=Beijing/O=Enterprise/OU=K8s/CN=api.shop.local"

cat > ingress.ext <<EOF
authorityKeyIdentifier=keyid,issuer
basicConstraints=CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = api.shop.local
DNS.2 = *.shop.local
DNS.3 = shop-service
DNS.4 = shop-service.shop.svc.cluster.local
EOF

openssl x509 -req -in ingress.csr -CA root-ca.crt -CAkey root-ca.key -CAcreateserial \
    -out ingress.crt -days 730 -sha256 -extfile ingress.ext

# Copy root CA to trusted system location for curl / host testing if desired
echo "All certificates generated successfully in $(pwd)"
ls -la *.crt *.key
