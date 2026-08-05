FROM alpine:3.20 AS build

RUN apk add --no-cache build-base
COPY src/boot_release_probe.c /src/boot_release_probe.c
RUN cc -O2 -std=c11 -Wall -Wextra -Werror -D_GNU_SOURCE -static \
    /src/boot_release_probe.c -o /boot-release-probe \
    && strip /boot-release-probe

FROM scratch

COPY --from=build /boot-release-probe /boot-release-probe

ENTRYPOINT ["/boot-release-probe"]
