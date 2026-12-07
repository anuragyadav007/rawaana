ARG NODE_IMAGE=node:24-bookworm-slim
FROM ${NODE_IMAGE}
WORKDIR /app
ENV NODE_ENV=production
COPY server.mjs hub-repository.mjs network-lifecycle.mjs ./
RUN mkdir -p /data && chown node:node /data
USER node
CMD ["node", "server.mjs"]
