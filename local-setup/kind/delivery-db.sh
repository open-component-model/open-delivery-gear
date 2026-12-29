#!/usr/bin/env bash

# Installs a plain postgres:18 delivery-db (Service + Deployment) into the kind cluster.
# Expects a `kc` kubectl wrapper in the calling script.
#
# The delivery-service chart expects a secret named delivery-db-password with
# key postgres-password, created by the bootstrapping chart from values.yaml
# (secrets.delivery-db[].password).
#
# Pod labels match the default ODG egress NetworkPolicies (netpol.dbPodLabels):
#   app.kubernetes.io/name: postgresql
#   app.kubernetes.io/component: primary
# The delivery-service chart's namespace-wide default-deny blocks ingress, so an
# ingress NetworkPolicy is shipped here. It admits TCP 5432 only from pods labelled
# delivery-db-client=true (delivery-service and the DB-consuming extensions). Not
# using the chart's netpol.databaseIngress keeps kind-up working with releases
# that predate it.
#
# Usage: install_delivery_db <namespace> [<pvc-name>]
#   Without a PVC the data lives in the container and is lost on pod restart.
#   With a PVC it is mounted at /var/lib/postgresql (postgres >= 18 layout,
#   PGDATA=/var/lib/postgresql/18/docker).
install_delivery_db() {
  local namespace="$1"
  local pvc_name="${2:-}"
  local volume_mounts=""
  local volumes=""

  if [ -n "${pvc_name}" ]; then
    volume_mounts="
          volumeMounts:
            - name: data
              mountPath: /var/lib/postgresql"
    volumes="
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: ${pvc_name}"
  fi

  echo ">>> Installing delivery-db (postgres:18-alpine)"
  kc apply -f - <<EOF
apiVersion: v1
kind: Service
metadata:
  name: delivery-db
  namespace: ${namespace}
spec:
  selector:
    app.kubernetes.io/name: postgresql
    app.kubernetes.io/component: primary
  ports:
    - port: 5432
      targetPort: 5432
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: delivery-db
  namespace: ${namespace}
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: postgresql
      app.kubernetes.io/component: primary
  template:
    metadata:
      labels:
        app.kubernetes.io/name: postgresql
        app.kubernetes.io/component: primary
    spec:
      containers:
        - name: postgres
          image: postgres:18-alpine
          args: [-c, max_connections=200]
          env:
            - name: POSTGRES_USER
              value: postgres
            - name: POSTGRES_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: delivery-db-password
                  key: postgres-password
            - name: POSTGRES_DB
              value: postgres
          ports:
            - containerPort: 5432
          readinessProbe:
            exec:
              command: [pg_isready, -U, postgres]
            initialDelaySeconds: 5
            periodSeconds: 5
          resources:
            requests:
              cpu: 250m
              memory: 256Mi${volume_mounts}${volumes}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-ingress-to-delivery-db
  namespace: ${namespace}
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/name: postgresql
      app.kubernetes.io/component: primary
  policyTypes:
    - Ingress
  ingress:
    - from:
        - podSelector:
            matchLabels:
              delivery-db-client: "true"
      ports:
        - port: 5432
          protocol: TCP
EOF
  echo "Waiting for delivery-db to become ready..."
  kc rollout status deployment/delivery-db \
    --namespace "${namespace}" \
    --timeout=120s
  echo ">>> ✅ delivery-db ready"
}
