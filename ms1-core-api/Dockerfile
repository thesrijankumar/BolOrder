# ms1-core-api — Express API
# Targets:
#   runtime  → the API container (production deps only)
#   migrate  → one-off container that runs drizzle-kit migrations (needs devDeps)

FROM node:20-alpine AS base
WORKDIR /app

# Production dependencies only (cached until package-lock.json changes)
FROM base AS deps
COPY package.json package-lock.json ./
RUN npm ci --omit=dev

# Full dependency tree, including drizzle-kit, for running migrations
FROM base AS migrate
COPY package.json package-lock.json ./
RUN npm ci
COPY . .
CMD ["npm", "run", "db:migrate"]

FROM base AS runtime
ENV NODE_ENV=production
COPY --from=deps /app/node_modules ./node_modules
COPY . .
# Audio uploads land here; mount a volume over it in production
RUN mkdir -p uploads/audio && chown -R node:node uploads
USER node
EXPOSE 3000
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/api/health || exit 1
CMD ["node", "src/server.js"]
