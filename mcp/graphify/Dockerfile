# graphify-mcp - minimal stdio MCP sidecar image (zero runtime dependencies).
#
# The OFM gateway (OpenAI-compatible endpoint, default
# http://host.docker.internal:41899/v1/chat/completions) is NOT bundled into
# this image. It runs separately - on the host or in another container - and
# this sidecar only calls it over HTTP.
#
# The bearer key is provided at RUNTIME and is never baked into the image:
#   -e OFM_KEY_FILE=/run/secrets/settings.json  (JSON file mounted read-only)
#   or -e OFM_KEY=<raw token>
FROM node:22-alpine

WORKDIR /app

COPY package.json server.mjs ./

# Defaults; override at runtime with -e.
# host.docker.internal lets the container reach a gateway bound to the host
# loopback. On Linux, run with: --add-host=host.docker.internal:host-gateway
ENV OFM_ENDPOINT=http://host.docker.internal:41899/v1/chat/completions \
    OFM_MODEL=kilo-auto/free

# Dependency-free healthcheck: verifies the shipped server script still parses.
# A stdio MCP server has no listen port to probe, so upstream gateway health is
# intentionally not part of this check.
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD node --check /app/server.mjs || exit 1

USER node

# stdio transport: the MCP client attaches stdin/stdout (docker run -i).
CMD ["node", "server.mjs"]
