# Unprivileged variant: runs as UID 101 and listens on 8080
FROM ghcr.io/nginx/nginx-unprivileged:1.31.11-alpine
# Apply security fixes released after the base image was built
USER root
RUN apk upgrade --no-cache
COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY index.html app.js style.css /usr/share/nginx/html/
USER 101
