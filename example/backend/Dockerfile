FROM hexpm/elixir:1.19.5-erlang-27.3.4-alpine-3.22.4

RUN apk update && apk upgrade && \
    apk add --no-cache \
        ca-certificates \
        bash \
        curl \
        git && \
    addgroup -S -g 10001 backend && \
    adduser -S -D -u 10001 -G backend -h /home/backend backend && \
    mkdir /app && chown backend:backend /app

RUN echo America/Montreal > /etc/timezone

ENV HOME=/home/backend
WORKDIR /app
USER backend:backend

RUN mix local.hex --force && \
    mix local.rebar --force

EXPOSE 4001

COPY --chown=backend:backend mix.exs mix.lock ./
RUN mix do deps.get, deps.compile

COPY --chown=backend:backend . .

CMD ["mix", "phx.server"]
