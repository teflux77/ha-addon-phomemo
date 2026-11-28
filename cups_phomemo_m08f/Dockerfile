ARG BUILD_FROM=ghcr.io/home-assistant/amd64-base:3.19
FROM ${BUILD_FROM}
RUN apk add --no-cache cups cups-filters cups-client avahi avahi-compat-libdns_sd bluez bluez-deprecated dbus dbus-libs python3 py3-pip py3-wheel gcc g++ cmake make git musl-dev linux-headers jpeg-dev zlib-dev bash jq sudo shadow iproute2
RUN git clone --depth 1 https://github.com/PassionateBytes/phomemo-driver.git /tmp/phomemo \
    && pip3 install --no-cache-dir --break-system-packages /tmp/phomemo \
    && rm -rf /tmp/phomemo
COPY run.sh /
RUN chmod a+x /run.sh
EXPOSE 631 5353/udp
CMD [ "/run.sh" ]
