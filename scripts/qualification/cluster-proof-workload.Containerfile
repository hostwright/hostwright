ARG PROOF_BASE
FROM ${PROOF_BASE}
WORKDIR /opt/hostwright-proof
COPY cluster-proof-workload.py .
USER 65534:65534
ENTRYPOINT ["python3", "-B", "/opt/hostwright-proof/cluster-proof-workload.py", "--bind", "0.0.0.0", "--port", "8080"]
