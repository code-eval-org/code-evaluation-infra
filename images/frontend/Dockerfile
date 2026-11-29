# syntax=docker/dockerfile:1
# Build context: root of code-evaluation-frontend (Student 1's Next.js app).
FROM node:20-alpine

ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1

WORKDIR /app

COPY package.json package-lock.json ./
RUN npm ci

COPY . .
RUN npm run build

RUN addgroup -g 10001 -S nodejs \
    && adduser -u 10001 -S -G nodejs nextjs \
    && chown -R nextjs:nodejs /app

USER nextjs
EXPOSE 3000

CMD ["npm", "start"]
