package android.os;

/** Compile-time stand-in for android.os.Handler; JVM tests never call it. */
public class Handler {
    public Handler(Looper looper) {
        throw new RuntimeException("Stub!");
    }

    public final boolean post(Runnable r) {
        throw new RuntimeException("Stub!");
    }
}
