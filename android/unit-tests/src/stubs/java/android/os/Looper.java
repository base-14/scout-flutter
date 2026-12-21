package android.os;

/** Compile-time stand-in for android.os.Looper; JVM tests never call it. */
public final class Looper {
    private Looper() {}

    public static Looper getMainLooper() {
        throw new RuntimeException("Stub!");
    }

    public Thread getThread() {
        throw new RuntimeException("Stub!");
    }
}
