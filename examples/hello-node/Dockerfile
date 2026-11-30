FROM node:22-alpine
WORKDIR /app
COPY server.js ./
COPY behaviour* version* ./
USER node
ENV NODE_ENV=production PORT=3000
EXPOSE 3000
CMD ["node", "server.js"]
