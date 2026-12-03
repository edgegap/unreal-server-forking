# Build the fork-signal helper (a 30-line C program that calls sigqueue).
FROM ubuntu:22.04 AS helper
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/*
COPY fork-signal.c /src/fork-signal.c
RUN gcc -O2 -Wall -o /fork-signal /src/fork-signal.c

FROM ubuntu:22.04
# tini: PID 1 that forwards signals (-g: to the whole process group) and reaps orphans.
# procps: pgrep for launch.sh. iproute2: ss, to check the UDP listeners.
RUN apt-get update && apt-get install -y --no-install-recommends tini procps iproute2 ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --uid 1000 ue

COPY --from=helper /fork-signal /usr/local/bin/fork-signal
COPY launch.sh mem-report.sh /usr/local/bin/
RUN chmod 755 /usr/local/bin/launch.sh /usr/local/bin/mem-report.sh /usr/local/bin/fork-signal
# Output of: RunUAT BuildCookRun -project=ForkProof.uproject -server -noclient -platform=Linux ... -archive
COPY --chown=ue:ue Packaged/LinuxServer /home/ue/server

USER ue
WORKDIR /home/ue
EXPOSE 7777/udp 7778/udp 7779/udp
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/usr/local/bin/launch.sh"]
