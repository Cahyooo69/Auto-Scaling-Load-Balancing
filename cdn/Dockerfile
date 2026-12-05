FROM nginx:alpine

RUN mkdir -p /var/cache/nginx/cdn /usr/share/nginx/cdn-fallback && \
    chown -R nginx:nginx /var/cache/nginx

# Bake static fallback copy so CDN stays 100% independent of Load Balancer & App Workers
COPY app/public/img /usr/share/nginx/cdn-fallback/img
COPY app/public/css /usr/share/nginx/cdn-fallback/css
COPY app/public/js /usr/share/nginx/cdn-fallback/js
COPY cdn/cdn.conf /etc/nginx/nginx.conf

EXPOSE 80

CMD ["nginx", "-g", "daemon off;"]
