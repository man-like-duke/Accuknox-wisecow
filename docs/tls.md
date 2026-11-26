# TLS for Wisecow (cert-manager + Let's Encrypt)

No certificate, private key, or ACME account key is stored in Git. cert-manager
creates them inside the cluster at runtime.

## 1. Choose the hostname

Pick a public DNS name you control, e.g. `wisecow.example.org`. Then replace the
placeholders (keep them out of commits that contain real values if you prefer):

```bash
HOST=wisecow.example.org
EMAIL=you@example.org
sed -i "s/WISECOW_HOSTNAME/${HOST}/g" k8s/ingress.yaml
sed -i "s/ACME_EMAIL/${EMAIL}/g" k8s/cert-manager/clusterissuer-*.yaml
```

Let's Encrypt cannot issue certificates for `example.com`-style reserved domains.

## 2. DNS requirement (mandatory)

- Create an **A record** (or **AAAA** for IPv6) for `HOST` pointing to the external
  address of the ingress controller's LoadBalancer:
  `kubectl -n ingress-nginx get svc` (or your controller's namespace).
- HTTP-01 validation connects to `http://HOST/.well-known/acme-challenge/...` on
  **port 80**. Port 80 must be open to the internet, and DNS must resolve before
  issuance is attempted.
- Without DNS, the Order stays `pending` and no certificate is issued.

## 3. Install prerequisites (cluster admin, one time)

1. An Ingress controller that is **still maintained** (ingress-nginx was retired in
   March 2026). Its `IngressClass` name must match `ingressClassName` in
   `k8s/ingress.yaml` and in the ClusterIssuer solvers.
2. cert-manager (install the CRDs before applying the issuers), following the
   official docs for the version you choose:
   <https://cert-manager.io/docs/installation/>

## 4. Apply in order

```bash
kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/cert-manager/clusterissuer-letsencrypt-staging.yaml
kubectl apply -f k8s/service.yaml -f k8s/deployment.yaml
kubectl apply -f k8s/ingress.yaml
```

Do **not** apply `k8s/cert-manager/clusterissuer-letsencrypt-prod.yaml` until
staging has succeeded (step 6).

## 5. How issuance works

1. The Ingress carries `cert-manager.io/cluster-issuer` and a `tls` block.
2. cert-manager's ingress-shim creates a `Certificate` for `HOST` into Secret
   `wisecow-tls`.
3. cert-manager creates an ACME `Order` and a `Challenge` (HTTP-01). It starts a
   temporary solver Ingress that serves the token at `/.well-known/acme-challenge/`.
4. Let's Encrypt fetches the token over HTTP from the public internet. On success it
   signs the CSR.
5. cert-manager writes `tls.crt` and `tls.key` into `wisecow-tls` and removes the
   temporary solver Ingress.
6. The controller serves HTTPS with that Secret. HTTP requests are redirected to
   HTTPS by the controller-specific annotations.

The ACME account key lives in `letsencrypt-*-account-key`, also in the cluster.

## 6. Verify (staging first)

```bash
kubectl -n wisecow get certificate,certificaterequest,order,challenge
kubectl -n wisecow describe certificate wisecow-tls   # must show Ready=True
curl -sI http://HOST/ | head -n 3                     # expect 308/301 -> https
curl -vI https://HOST/ 2>&1 | grep -E 'issuer|subject'
```

Staging certificates are issued by "(STAGING) ..." and browsers will not trust them.
That is expected. It proves the path works.

Only after staging is `Ready=True`:

1. Change the Ingress annotation to `cert-manager.io/cluster-issuer: letsencrypt-prod`.
2. Delete the stale Secret so the production certificate is requested:
   `kubectl -n wisecow delete secret wisecow-tls`
3. Apply the production issuer and re-verify. Issuer name changes are not picked up
   automatically for an existing certificate.

## 7. Renewal

- Let's Encrypt certificates are short-lived (90 days at the time of writing;
  check the current policy).
- cert-manager renews automatically when about one third of the lifetime remains
  (default `renewBefore`), by repeating the same HTTP-01 flow.
- Renewal needs port 80 open and the DNS record unchanged. Failures appear as
  `Certificate` `Ready=False` and in the cert-manager controller logs. Monitor them,
  e.g. with a Prometheus alert on `certmanager_certificate_expiration_timestamp_seconds`.

## 8. Known limits

- Only the Ingress controller's HTTP-01 solver is configured. DNS-01 is needed for
  wildcard certificates.
- The HTTP-to-HTTPS redirect annotations are ingress-nginx specific. With another
  controller, configure its equivalent.
- **Not yet tested** against a real hostname or cluster in this repository. The
  manifests were validated for schema and lint only (see the summary for what was
  and was not run).
