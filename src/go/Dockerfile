# ---- build stage ----
FROM golang:1.22-alpine AS builder
WORKDIR /src
# Cache deps with go.mod/go.sum
COPY go.mod go.sum ./
RUN go mod download
# Bring in sources
COPY . .
# Static binary, no cgo (runs on any linux node)
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -o /out/shop-service ./cmd

# ---- runtime stage ----
FROM alpine:3.20
WORKDIR /app
# tzdata for readable logs
RUN apk add --no-cache ca-certificates tzdata && cp /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
COPY --from=builder /out/shop-service /app/shop-service
EXPOSE 8080
ENTRYPOINT ["/app/shop-service"]
