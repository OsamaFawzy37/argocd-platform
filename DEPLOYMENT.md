# Argo CD Platform — Deployment Guide

This guide walks through deploying the `argocd-platform` GitOps setup on any Kubernetes cluster using the **App-of-Apps** pattern with NGINX Ingress and TLS termination.

## Repository Structure

```text
argocd-platform/
├── root-app.yaml                # Root Application pointing to apps/
├── argocd.crt                   # Self-signed TLS cert for argocd.local (dev/local only)
├── argocd.key                   # Private key for argocd.local (dev/local only)
└── apps/
    ├── my-apps-project.yaml     # AppProject 'my-apps' (source repos & allowed namespaces)
    ├── appset.yaml              # ApplicationSet 'my-apps-set' (dot-net-app, java-app)
    ├── guestbook-app.yaml       # Sample Application 'guestbook-from-git'
    └── argocd-ingress.yaml      # NGINX Ingress for https://argocd.local
```

> **Security note:** `argocd.key` is currently committed to this repository for local testing. In shared or production environments, generate certificates per cluster (or use `cert-manager`) and avoid committing private keys to Git.

## Prerequisites

- A running Kubernetes cluster (e.g., `kind`, `minikube`, `k3s`, or cloud K8s)
- `kubectl` configured for the target cluster
- **NGINX Ingress Controller** installed (`ingressClassName: nginx`)
- `openssl` (if generating a new TLS certificate)

## 1. Install Argo CD

```bash
kubectl create namespace argocd
kubectl apply -n argocd -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml
kubectl rollout status deployment/argocd-server -n argocd --timeout=180s
```

## 2. Enable `argocd-server` Insecure Mode (Fixes `307` Redirect Loop)

`apps/argocd-ingress.yaml` terminates TLS at NGINX and forwards plain **HTTP** to `argocd-server:80`:

```yaml
annotations:
  nginx.ingress.kubernetes.io/force-ssl-redirect: "true"
  nginx.ingress.kubernetes.io/backend-protocol: "HTTP"
```

By default, `argocd-server` expects TLS on its side and responds with `HTTP/2 307 Temporary Redirect` to `https://argocd.local/`, causing an infinite redirect loop behind the ingress.

Patch `argocd-cmd-params-cm` to enable insecure mode and restart `argocd-server`:

```bash
kubectl patch configmap argocd-cmd-params-cm -n argocd \
  --type merge \
  -p '{"data":{"server.insecure":"true"}}'

kubectl rollout restart deployment/argocd-server -n argocd
kubectl rollout status deployment/argocd-server -n argocd --timeout=120s
```

> **Alternative:** Instead of setting `server.insecure: "true"`, you can change `apps/argocd-ingress.yaml` to use `nginx.ingress.kubernetes.io/backend-protocol: "HTTPS"` and backend port `443`.

## 3. Create the TLS Secret (`argocd-tls`)

Option A — Generate a fresh self-signed certificate with the proper SAN (`DNS:argocd.local`):

```bash
openssl req -x509 -nodes -days 365 -newkey rsa:2048 \
  -keyout argocd.key \
  -out argocd.crt \
  -subj "/CN=argocd.local/O=argocd" \
  -addext "subjectAltName=DNS:argocd.local"

kubectl create secret tls argocd-tls \
  --cert=argocd.crt \
  --key=argocd.key \
  -n argocd \
  --dry-run=client -o yaml | kubectl apply -f -
```

Option B — Use the existing `argocd.crt` and `argocd.key` in this repo (local dev only):

```bash
kubectl create secret tls argocd-tls \
  --cert=argocd.crt \
  --key=argocd.key \
  -n argocd \
  --dry-run=client -o yaml | kubectl apply -f -
```

## 4. Configure Local DNS (`/etc/hosts`)

Point `argocd.local` to your ingress IP.

- For **Kind**, check the node IP (or use `127.0.0.1` if ports `80`/`443` are mapped on the host):
  ```bash
  kubectl get nodes -o wide
  ```
- For a **LoadBalancer** ingress, use its `EXTERNAL-IP`:
  ```bash
  kubectl get svc -n ingress-nginx ingress-nginx-controller
  ```

Then add the entry to `/etc/hosts` (replace `<INGRESS_IP>`):

```bash
echo "<INGRESS_IP>  argocd.local" | sudo tee -a /etc/hosts
```

## 5. Bootstrap the Platform (`root-app.yaml`)

Apply `root-app.yaml`. Argo CD will automatically sync everything under `apps/` (`my-apps` project, `my-apps-set` ApplicationSet, `guestbook-from-git`, and `argocd-server-ingress`) with `prune: true` and `selfHeal: true`:

```bash
kubectl apply -f root-app.yaml
```

## 6. Verify the Deployment

```bash
# Check pods and ingress
kubectl get pods -n argocd
kubectl get ingress -n argocd
kubectl get applications -n argocd

# Verify HTTPS endpoint (expect HTTP/2 200)
curl -sSkI -L https://argocd.local | head -n 15
curl -sSk https://argocd.local | grep -i -o '<title>[^<]*</title>'
```

Open `https://argocd.local` in your browser.

## 7. Get the Initial Admin Password

```bash
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d; echo
```

Log in with username `admin` and the printed password.

## Adding a New App to `my-apps-set`

1. Add the target namespace to `spec.destinations` in `apps/my-apps-project.yaml`.
2. Add a new element under `spec.generators[0].list.elements` in `apps/appset.yaml`:
   ```yaml
   - appName: my-new-app
     repoURL: https://github.com/OsamaFawzy37/my-new-app.git
     path: k8s
     namespace: my-new-app
   ```
3. Commit and push to `main`. `root-app` will automatically sync the new app.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `ERR_TOO_MANY_REDIRECTS` / repeated `HTTP/2 307` to `https://argocd.local/` | `argocd-ingress.yaml` uses `backend-protocol: "HTTP"`, but `argocd-server` is not in insecure mode | Run Step 2 (`server.insecure: "true"` in `argocd-cmd-params-cm` + restart `deployment/argocd-server`) |
| Browser certificate warning / `curl` exit `60` | `argocd-tls` is a self-signed certificate | Trust `argocd.crt` in your OS/browser, or replace with a CA-signed / `cert-manager` cert. If HSTS blocks clicking through, clear HSTS for `argocd.local` in your browser |
| Temporary `502 Bad Gateway` right after restart | Old `argocd-server` endpoint terminating during rollout | Wait for `kubectl rollout status deployment/argocd-server -n argocd` and retry |
| `argocd.local` unreachable | Missing/stale `/etc/hosts` entry or ingress controller not running | Re-check Step 4 and `kubectl get pods -n ingress-nginx` |

