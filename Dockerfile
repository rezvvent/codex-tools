FROM swift:6.3.3-bookworm AS build
WORKDIR /src
COPY Package.swift Package.resolved ./
COPY Sources/ Sources/
COPY Tests/ Tests/
RUN swift build --disable-automatic-resolution -c release --product switchboard-gateway --jobs 4

FROM swift:6.3.3-bookworm
RUN groupadd --gid 10001 switchboard \
    && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin switchboard \
    && install -d -o 10001 -g 10001 -m 0700 /var/lib/switchboard
COPY --from=build /src/.build/release/switchboard-gateway /usr/local/bin/switchboard-gateway
USER 10001:10001
ENTRYPOINT ["/usr/local/bin/switchboard-gateway"]
CMD ["serve", "--config", "/etc/switchboard/config.json"]
