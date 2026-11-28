ARG BUILD_FROM=docker.io/library/debian:trixie-slim
FROM ${BUILD_FROM}

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential gcc make git pkgconf curl ca-certificates \
        libcups2-dev libcjson-dev \
        libavahi-client-dev libavahi-common-dev \
        libgnutls28-dev libjpeg-dev libpng-dev zlib1g-dev \
        bluez dbus avahi-daemon avahi-utils \
        python3 python3-pip \
        jq procps sudo openssl nginx \
    && rm -rf /var/lib/apt/lists/*

# pappl 1.3.1 construit depuis les sources avec un correctif de compatibilite
# Windows : les operations privees (opcode >= 0x4000, extensions IPP Microsoft)
# envoyees sans printer-uri ne doivent pas etre rejetees en bad-request.
# Elles suivent le dispatch standard qui repond proprement
# "operation not supported" - requis pour que l installation IPP de
# Windows (Microsoft IPP Class Driver) reussisse.
RUN curl -sL https://github.com/michaelrsweet/pappl/releases/download/v1.3.1/pappl-1.3.1.tar.gz -o /tmp/pappl.tgz \
    && tar xzf /tmp/pappl.tgz -C /tmp \
    && sed -i 's|op != IPP_OP_CUPS_GET_PRINTERS))|op != IPP_OP_CUPS_GET_PRINTERS \&\& op < IPP_OP_PRIVATE))|' /tmp/pappl-1.3.1/pappl/client-ipp.c \
    && grep -q "op < IPP_OP_PRIVATE" /tmp/pappl-1.3.1/pappl/client-ipp.c \
    && cd /tmp/pappl-1.3.1 \
    && ./configure --prefix=/usr/local \
    && make -j"$(nproc)" \
    && make install \
    && ldconfig \
    && PKG_CONFIG_PATH=/usr/local/lib/pkgconfig pkg-config --modversion pappl \
    && rm -rf /tmp/pappl.tgz /tmp/pappl-1.3.1

RUN git clone --depth 1 https://github.com/PassionateBytes/phomemo-driver.git /tmp/phomemo \
    && pip3 install --break-system-packages /tmp/phomemo/src/phomemo \
    && PKG_CONFIG_PATH=/usr/local/lib/pkgconfig make -C /tmp/phomemo/src/printer-app \
    && find /tmp/phomemo -type f -name "phomemo-printer-app" -perm -u+x -exec cp {} /usr/local/bin/ \; \
    && rm -rf /tmp/phomemo \
    && phomemo-bridge --version && phomemo-printer-app --version

COPY . /context
COPY run.sh /
RUN chmod a+x /run.sh

EXPOSE 8000 631 5353/udp

CMD [ "/run.sh" ]
