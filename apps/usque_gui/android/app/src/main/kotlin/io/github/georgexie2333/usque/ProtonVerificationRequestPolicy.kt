package io.github.georgexie2333.usque

/**
 * Pure decision for [ProtonVerificationWindow.shouldInterceptRequest],
 * extracted so host-side unit tests can prove the blank-page behaviour
 * without a WebView.
 *
 * The security boundary (which hosts the page may load) is enforced here
 * for subresources; main-frame navigation is additionally gated by
 * shouldOverrideUrlLoading, which only allows the session URL (and the
 * proxy probe URLs while the probe runs). Returning [ALLOW] for a
 * main-frame request therefore cannot navigate the puzzle to an
 * arbitrary host — it only lets the WebView report a load failure
 * through onReceivedError instead of rendering an empty body.
 */
internal enum class ProtonVerificationIntercept {
    ALLOW,
    EMPTY,
}

internal object ProtonVerificationRequestPolicy {
    val ALLOWED_HOSTS = setOf("verify.proton.me", "verify-api.proton.me", "account.proton.me")

    fun decide(
        scheme: String?,
        host: String?,
        isForMainFrame: Boolean,
        windowAlive: Boolean,
        proxyMatches: Boolean,
    ): ProtonVerificationIntercept {
        if (windowAlive && proxyMatches) return ProtonVerificationIntercept.ALLOW
        if (!windowAlive || scheme != "https" || host !in ALLOWED_HOSTS) {
            // M6-R8: never answer a main-frame load with an empty body.
            // The dialog would stay white with no error; let the WebView
            // fail loudly through onReceivedError (PROTON_VERIFICATION_LOAD)
            // instead. Subresources keep the empty body so the page cannot
            // pull content from outside the allowlist.
            if (windowAlive && isForMainFrame && scheme == "https") return ProtonVerificationIntercept.ALLOW
            return ProtonVerificationIntercept.EMPTY
        }
        return ProtonVerificationIntercept.ALLOW
    }
}
