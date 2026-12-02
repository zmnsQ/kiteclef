FROM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . ./
RUN CGO_ENABLED=0 go build -trimpath -o /out/control ./cmd/control
FROM alpine:3.23
RUN apk add --no-cache ca-certificates
COPY --from=build /out/control /usr/local/bin/control
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/control"]
