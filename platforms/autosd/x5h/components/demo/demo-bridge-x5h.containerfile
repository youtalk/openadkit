# The demo bridge image: the bridge base plus the three demo files, so that one
# image update carries them. The base exists only on a board, so build there:
#   podman build -f components/demo/demo-bridge-x5h.containerfile \
#     -t localhost/x5h-demo-bridge:latest components
FROM localhost/openadkit-bridge:latest
COPY nodes/vp_heartbeat.py /autoware/vp_heartbeat.py
COPY nodes/control_restamp.py /autoware/nodes/control_restamp.py
COPY demo/bridge-demo.yaml /autoware/bridge-config.yaml
