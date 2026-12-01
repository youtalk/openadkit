# The adas-dashboard page on the board. Build context: adas-dashboard/dist.
# busybox 1.37, pinned by its linux/arm64 digest. No RUN step, so the build
# needs no emulation on an amd64 host.
FROM docker.io/library/busybox@sha256:d82c2ab94640ded77cf76514ce6a84870761105058a4a9e51b05a8a79be97a6c
COPY . /www/
ENTRYPOINT ["httpd", "-f", "-p", "8070", "-h", "/www"]
