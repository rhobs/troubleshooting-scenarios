#!/bin/bash
set -e

echo "Scenario 01 — Payments API Failure"
echo ""

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$SCRIPT_DIR"

sedi() {
  if sed --version >/dev/null 2>&1; then
    sed -i "$@"
  else
    sed -i '' "$@"
  fi
}

MANIFESTS=$(mktemp -d)
trap 'rm -rf $MANIFESTS' EXIT
cp -r manifests/* "$MANIFESTS/"

if [ "${SINGLE_USER:-}" = "1" ]; then
  # Both services use a single "dbuser" account
  sedi 's/PGUSER: reporting/PGUSER: dbuser/' "$MANIFESTS/shared-services/01-secrets.yaml"
  sedi 's/PGPASSWORD: reporting123/PGPASSWORD: dbuser123/' "$MANIFESTS/shared-services/01-secrets.yaml"
  sedi 's/PGUSER: payments/PGUSER: dbuser/' "$MANIFESTS/payments/01-secrets.yaml"
  sedi 's/PGPASSWORD: payments123/PGPASSWORD: dbuser123/' "$MANIFESTS/payments/01-secrets.yaml"

  # Replace two CREATE USER/GRANT blocks with a single dbuser
  sedi "s/CREATE USER reporting WITH PASSWORD 'reporting123';/CREATE USER dbuser WITH PASSWORD 'dbuser123';/" \
    "$MANIFESTS/shared-services/02-postgres.yaml"
  sedi "s/GRANT SELECT ON ALL TABLES IN SCHEMA public TO reporting;/GRANT SELECT ON ALL TABLES IN SCHEMA public TO dbuser;/" \
    "$MANIFESTS/shared-services/02-postgres.yaml"
  sedi "/CREATE USER payments/d" \
    "$MANIFESTS/shared-services/02-postgres.yaml"
  sedi "/GRANT.*TO payments;/d" \
    "$MANIFESTS/shared-services/02-postgres.yaml"

  # Upgrade database connection alert to critical (easy mode keeps it as warning)
  sedi '/PostgresqlTooManyConnections/,/severity:/{
s/severity: warning/severity: critical/
}' "$MANIFESTS/shared-services/05-prometheusrules.yaml"

  # Add warning-level payment alert (easy mode only has critical)
  cat > "$MANIFESTS/payments/03-monitoring-warning.yaml" <<'ALERT'
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: payment-alerts-warning
  namespace: payments
  labels:
    openshift.io/prometheus-rule-evaluation-scope: leaf-prometheus
spec:
  groups:
    - name: payments.business.warning
      rules:
        - alert: PaymentErrorRateHigh
          expr: |
            sum(rate(http_requests_total{namespace="payments", code=~"5.."}[1m]))
            / sum(rate(http_requests_total{namespace="payments"}[1m])) * 100 > 3
          for: 1m
          labels:
            severity: warning
          annotations:
            summary: Payment error rate exceeding threshold
            description: Payment error rate is {{ $value | printf "%.2f" }}%, which
              exceeds the 3% threshold.
ALERT

  echo "=== Single-user mode: all services will use 'dbuser' ==="
else
  rm -f "$MANIFESTS/shared-services/04-reconciliation-service.yaml"
  sedi '/alert: PostgresqlConnectionsHigh/,/alert: PostgresqlTooManyConnections/{
/alert: PostgresqlTooManyConnections/!d
}' "$MANIFESTS/shared-services/05-prometheusrules.yaml"
  echo "=== Easy mode: reduced alerts, no red herring ==="
fi

if [ "${SINGLE_NAMESPACE:-}" = "1" ]; then
  rm -f "$MANIFESTS/shared-services/00-namespace.yaml"

  sedi 's/namespace: shared-services/namespace: payments/g' "$MANIFESTS/shared-services/"*.yaml

  sedi 's/namespace="shared-services"/namespace="payments"/g' "$MANIFESTS/shared-services/05-prometheusrules.yaml"

  sedi 's/^  labels:$/  labels:\
    openshift.io\/user-monitoring: '"'"'true'"'"'/' "$MANIFESTS/payments/00-namespace.yaml"

  sedi 's/postgres\.shared-services\.svc\.cluster\.local/postgres/' "$MANIFESTS/payments/02-payments-api.yaml"

  echo "=== Single-namespace mode: all services deploy to 'payments' ==="
fi

echo "=== Enabling user workload monitoring ==="
oc apply -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: cluster-monitoring-config
  namespace: openshift-monitoring
data:
  config.yaml: |
    enableUserWorkload: true
EOF

echo ""
echo "=== Cleaning up existing namespaces ==="
oc delete namespace shared-services --ignore-not-found --wait
oc delete namespace payments --ignore-not-found --wait

if [ "${SINGLE_NAMESPACE:-}" = "1" ]; then
  echo ""
  echo "=== Deploying to payments namespace ==="
  oc apply -f "$MANIFESTS/payments/00-namespace.yaml"
  oc apply -f "$MANIFESTS/shared-services/"
  oc -n payments wait --for=condition=available deployment/postgres --timeout=120s
  oc -n payments wait --for=condition=available deployment/reporting-service --timeout=120s
  oc apply -f "$MANIFESTS/payments/"
  oc -n payments wait --for=condition=available deployment/payments-api --timeout=120s
else
  echo ""
  echo "=== Deploying shared-services ==="
  oc apply -f "$MANIFESTS/shared-services/"
  oc -n shared-services wait --for=condition=available deployment/postgres --timeout=120s
  oc -n shared-services wait --for=condition=available deployment/reporting-service --timeout=120s

  echo ""
  echo "=== Deploying payments ==="
  oc apply -f "$MANIFESTS/payments/"
  oc -n payments wait --for=condition=available deployment/payments-api --timeout=120s
fi

ROUTE=$(oc -n payments get route payments-api -o jsonpath='{.spec.host}')
echo ""
echo "Done. All pods running with v1.0.1."
echo "Swagger UI: http://${ROUTE}/docs"
echo "API:        http://${ROUTE}/api/v1/process-payment"
