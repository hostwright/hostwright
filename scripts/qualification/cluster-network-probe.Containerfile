ARG PROOF_BASE
FROM ${PROOF_BASE}
WORKDIR /opt/hostwright-proof
COPY cluster-network-measurement.py .
USER 65534:65534
ENTRYPOINT ["python3", "-B", "/opt/hostwright-proof/cluster-network-measurement.py"]
CMD ["serve", "--bind", "0.0.0.0:8094"]
