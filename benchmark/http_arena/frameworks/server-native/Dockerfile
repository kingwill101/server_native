# Stage 1 — AOT compile the Dart server (hook bundles the prebuilt Zig lib)
FROM dart:stable AS build

WORKDIR /app
COPY pubspec.yaml ./
COPY server_native ./server_native
RUN dart pub get

COPY benchmark_http_server.dart ./benchmark_http_server.dart
RUN dart build cli --target benchmark_http_server.dart --output /app/build

# Stage 2 — Minimal runtime image
FROM debian:bookworm-slim

COPY --from=build /app/build/bundle /server
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

EXPOSE 8080
CMD ["/entrypoint.sh"]
