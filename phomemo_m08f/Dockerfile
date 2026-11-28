ARG BUILD_FROM=docker.io/library/debian:trixie-slim
FROM ${BUILD_FROM}

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential gcc make git pkgconf curl ca-certificates patch \
        libcups2-dev libcjson-dev \
        libavahi-client-dev libavahi-common-dev \
        libgnutls28-dev libjpeg-dev libpng-dev zlib1g-dev \
        bluez dbus avahi-daemon avahi-utils \
        python3 python3-pip \
        jq procps sudo openssl nginx \
    && rm -rf /var/lib/apt/lists/*

COPY . /context

# pappl 1.3.1 construit depuis les sources avec deux correctifs :
# 1. client-ipp.c : les operations privees Microsoft (>= 0x4000) sans
#    printer-uri ne sont plus rejetees en bad-request (installation IPP Windows)
# 2. job-process.c (patches/pappl-windows-raster.patch) : le pilote
#    "Microsoft PWG Raster Class Driver" envoie du raster sRGB alors que
#    l imprimante annonce sgray_8, et a une resolution differente ; on convertit
#    en niveaux de gris et on met a l echelle au lieu d avorter le job.
RUN curl -sL https://github.com/michaelrsweet/pappl/releases/download/v1.3.1/pappl-1.3.1.tar.gz -o /tmp/pappl.tgz \
    && tar xzf /tmp/pappl.tgz -C /tmp \
    && sed -i 's|op != IPP_OP_CUPS_GET_PRINTERS))|op != IPP_OP_CUPS_GET_PRINTERS \&\& op < IPP_OP_PRIVATE))|' /tmp/pappl-1.3.1/pappl/client-ipp.c \
    && grep -q "op < IPP_OP_PRIVATE" /tmp/pappl-1.3.1/pappl/client-ipp.c \
    && cd /tmp/pappl-1.3.1 \
    && patch -p1 < /context/patches/pappl-windows-raster.patch \
    && grep -q "rgb_to_gray" pappl/job-process.c \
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

COPY run.sh /
RUN chmod a+x /run.sh

EXPOSE 8000 631 5353/udp

CMD [ "/run.sh" ]
