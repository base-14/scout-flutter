// Standalone JVM project: the scout_flutter Android plugin module cannot run
// its unit tests on its own (it is only built inside a host Flutter app).
// This project compiles the plugin's Android-free sources from
// ../src/main/kotlin, against small android.os stubs, and runs the JUnit
// tests in ../src/test/kotlin, so CI can verify them with only a JDK.
rootProject.name = "scout-flutter-unit-tests"
