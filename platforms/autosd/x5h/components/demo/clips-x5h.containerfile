# The Act 3 clip player on the board. Build context: the act3/ directory of
# tier4/ces2027-demo. The base is the VisionPilot image (Renesas NDA material),
# named by tag only: build it on a machine that has the image.
ARG BASE=localhost/x5h-visionpilot:latest
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive
# The message packages must be version 1.13, like the bench image (Dockerfile.si).
RUN apt-get -o Acquire::Check-Date=false -o Acquire::Check-Valid-Until=false update \
    && apt-get install -y --no-install-recommends ros-jazzy-autoware-control-msgs ros-jazzy-autoware-vehicle-msgs \
    && dpkg-query -W -f '${Version}\n' ros-jazzy-autoware-control-msgs ros-jazzy-autoware-vehicle-msgs | grep -c '^1\.13\.' | grep -qx 2 \
    && rm -rf /var/lib/apt/lists/*
COPY . /act3/
ENTRYPOINT ["/act3/board/clips-entry.sh"]
