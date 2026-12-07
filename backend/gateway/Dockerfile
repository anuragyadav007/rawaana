ARG NODE_IMAGE=node:24-bookworm-slim
FROM ${NODE_IMAGE}
WORKDIR /app
ENV NODE_ENV=production
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts
COPY app.mjs policies.mjs limiter.mjs offline-limiter.mjs server.mjs ./
USER node
EXPOSE 4300
CMD ["node", "server.mjs"]
