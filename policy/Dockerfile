# OPA with the access policy built in, for Kubernetes (deploy/kubernetes). Compose mounts ./policy instead.
#   docker build -t <registry>/hdw/opa:<version> policy
FROM openpolicyagent/opa:1.22.2-static
COPY hdw/ /policy/hdw/
USER 65532:65532
ENTRYPOINT ["/opa"]
CMD ["run", "--server", "--addr=0.0.0.0:8181", "--ignore=*_test.rego", "--log-level=error", "/policy"]
