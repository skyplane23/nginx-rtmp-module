FROM ubuntu:24.04 AS deps
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential libpcre3-dev zlib1g-dev libssl-dev ca-certificates patch
WORKDIR /build
COPY nginx-1.23.0.tar.gz ./
RUN echo "820acaa35b9272be9e9e72f6defa4a5f2921824709f8aa4772c78ab31ed94cd1  nginx-1.23.0.tar.gz" | sha256sum -c - && tar -xzf nginx-1.23.0.tar.gz
FROM deps AS build
COPY . /build/nginx-rtmp-module-master/
RUN sed -i 's/\r$//' /build/nginx-rtmp-module-master/config
WORKDIR /build/nginx-1.23.0
RUN ./configure --with-http_ssl_module --add-module=../nginx-rtmp-module-master \
    --with-http_secure_link_module --with-http_auth_request_module > /tmp/configure.log \
    && make -j4 > /tmp/make.log && make install > /tmp/install.log

FROM ubuntu:24.04 AS runtime
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libpcre3 zlib1g libssl3t64 ffmpeg curl && rm -rf /var/lib/apt/lists/*
COPY --from=build /usr/local/nginx /usr/local/nginx
FROM runtime AS test
COPY lab/nginx.conf lab/test.sh /lab/
ENTRYPOINT ["/bin/bash", "/lab/test.sh"]
