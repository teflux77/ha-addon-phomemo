ARG BUILD_FROM=docker.io/library/debian:trixie-slim
FROM ${BUILD_FROM}

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential gcc make git pkgconf \
        libpappl-dev libcjson-dev libcups2-dev \
        bluez dbus avahi-daemon avahi-utils \
        python3 python3-pip \
        jq procps sudo openssl nginx curl \
    && rm -rf /var/lib/apt/lists/*

RUN git clone --depth 1 https://github.com/PassionateBytes/phomemo-driver.git /tmp/phomemo \
    && pip3 install --break-system-packages /tmp/phomemo/src/phomemo \
    && make -C /tmp/phomemo/src/printer-app \
    && find /tmp/phomemo -type f -name "phomemo-printer-app" -perm -u+x -exec cp {} /usr/local/bin/ \; \
    && rm -rf /tmp/phomemo \
    && phomemo-bridge --version && phomemo-printer-app --version

COPY . /context
COPY run.sh /
RUN chmod a+x /run.sh

EXPOSE 8000 631 5353/udp

CMD [ "/run.sh" ]
