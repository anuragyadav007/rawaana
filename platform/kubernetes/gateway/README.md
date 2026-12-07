# NGINX and Kubernetes gateway

NGINX terminates TLS and proxies only /api/ to Fastify on pod loopback. It replaces the forwarded client IP with its direct peer address and applies a per-pod burst limit. Fastify trusts only the same-pod NGINX connection and uses Redis for quotas shared across all replicas.

Build the gateway image using backend/gateway as the Docker build context. Set the image in your deployment overlay to the published gateway image and pin both gateway and NGINX to immutable digests before rollout. The base image reference rawaana-gateway:local is a placeholder. The cluster needs a TCP load balancer that preserves client IP with externalTrafficPolicy Local, Kubernetes Metrics Server for autoscaling, and a private Operations service reachable at http://rawaana-operations:4301. If another proxy sits upstream, configure trusted source IP handling for that topology before exposing the gateway.

Set the non-secret runtime values in `gateway.env` or override them in your environment-specific overlay. Keep the gateway loopback port aligned with the NGINX sidecar and probes. Provision these secrets through your deployment system:

- rawaana-gateway-tls with tls.crt and tls.key for the API hostname. Roll the NGINX pods when updating the certificate.
- rawaana-gateway-redis with url, an authenticated rediss:// connection string. Use a quota store with a no-eviction policy and separate namespaces across environments.

Use kubectl apply -k platform/kubernetes/gateway with the environment-specific overlay, or point kubectl at the overlay directory if separate. Check pod readiness, the certificate, the real client IP path, shared quotas across two pods, dependency failures and graceful rolling replacement before directing traffic here. Keep the raw Operations service private.
Apply domain-ingress.yaml in the namespace that hosts the gateway, Operations and Identity, with a CNI that enforces NetworkPolicy. Match the documented pod labels and expose domain services as ClusterIP only. Identity must be reachable at IDENTITY_ORIGIN, and Operations also needs its own private IDENTITY_ORIGIN setting to enforce permission checks.
