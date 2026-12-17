package io.github.georgexie2333.usque

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ProtonVerificationWindowPolicyTest {
    private fun decide(
        scheme: String? = "https",
        host: String? = "verify.proton.me",
        isForMainFrame: Boolean = false,
        windowAlive: Boolean = true,
        proxyMatches: Boolean = false,
    ): ProtonVerificationIntercept =
        ProtonVerificationRequestPolicy.decide(scheme, host, isForMainFrame, windowAlive, proxyMatches)

    @Test
    fun mainFrameToUnknownHostIsNotAnsweredWithAnEmptyBody() {
        // M6-R8: a main-frame load answered with an empty body renders a
        // blank dialog with no error. Let the WebView fail loudly through
        // onReceivedError (PROTON_VERIFICATION_LOAD) instead.
        assertEquals(
            ProtonVerificationIntercept.ALLOW,
            decide(host = "unknown.example.invalid", isForMainFrame = true),
        )
    }

    @Test
    fun subresourceToUnknownHostIsStillBlockedWithAnEmptyBody() {
        assertEquals(
            ProtonVerificationIntercept.EMPTY,
            decide(host = "unknown.example.invalid", isForMainFrame = false),
        )
    }

    @Test
    fun allowlistedHostsPassThroughForMainFrameAndSubresources() {
        for (host in ProtonVerificationRequestPolicy.ALLOWED_HOSTS) {
            assertEquals(ProtonVerificationIntercept.ALLOW, decide(host = host, isForMainFrame = true))
            assertEquals(ProtonVerificationIntercept.ALLOW, decide(host = host, isForMainFrame = false))
        }
    }

    @Test
    fun proxyProbeRequestsPassThrough() {
        assertEquals(
            ProtonVerificationIntercept.ALLOW,
            decide(host = "anything.invalid", isForMainFrame = true, proxyMatches = true),
        )
        assertEquals(
            ProtonVerificationIntercept.ALLOW,
            decide(host = "anything.invalid", isForMainFrame = false, proxyMatches = true),
        )
    }

    @Test
    fun deadWindowStillBlocksEverything() {
        assertEquals(
            ProtonVerificationIntercept.EMPTY,
            decide(host = "verify.proton.me", isForMainFrame = true, windowAlive = false),
        )
        assertEquals(
            ProtonVerificationIntercept.EMPTY,
            decide(host = "verify.proton.me", isForMainFrame = false, windowAlive = false),
        )
    }

    @Test
    fun nonHttpsRequestsAreBlocked() {
        assertEquals(
            ProtonVerificationIntercept.EMPTY,
            decide(scheme = "http", host = "verify.proton.me", isForMainFrame = false),
        )
        assertEquals(
            ProtonVerificationIntercept.EMPTY,
            decide(scheme = "http", host = "verify.proton.me", isForMainFrame = true),
        )
    }

    @Test
    fun cookieStallFallbackFiresOnlyAfterThreeSecondsWithoutCookies() {
        assertFalse(
            ProtonVerificationWindow.cookieStallFallbackDue(
                cookiesCleared = false,
                elapsedSinceOpenMs = 2999,
            ),
        )
        assertTrue(
            ProtonVerificationWindow.cookieStallFallbackDue(
                cookiesCleared = false,
                elapsedSinceOpenMs = 3000,
            ),
        )
        assertFalse(
            ProtonVerificationWindow.cookieStallFallbackDue(
                cookiesCleared = true,
                elapsedSinceOpenMs = 10000,
            ),
        )
    }
}
