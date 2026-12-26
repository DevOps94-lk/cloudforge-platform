package com.cloudforge.common.web;

import java.time.Clock;
import java.time.Instant;

import org.springframework.beans.factory.annotation.Value;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * The commit this backend was built from, so a deployment can prove which version answered (blue or
 * green) instead of trusting any HTTP 200. Public on purpose: it reveals only the commit SHA, which
 * the image's OCI revision label already carries. The Dockerfile sets CLOUDFORGE_BUILD_REVISION from
 * the REVISION build argument that CI passes; local builds report "unknown".
 *
 * <p>{@code startedAt} is when this backend instance started, so a new task after a deployment is
 * easy to tell from the one it replaced.
 *
 * <p>Served under /api so it takes the same CloudFront → ALB → backend path as the real API (the
 * actuator endpoints are not routed publicly).
 */
@RestController
class VersionController {

    private final String revision;
    private final Instant startedAt;

    VersionController(@Value("${cloudforge.build.revision:unknown}") String revision, Clock clock) {
        this.revision = revision;
        this.startedAt = clock.instant();
    }

    record VersionResponse(String revision, Instant startedAt) {
    }

    @GetMapping("/api/version")
    VersionResponse version() {
        return new VersionResponse(revision, startedAt);
    }
}
