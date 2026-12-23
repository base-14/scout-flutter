plugins {
  kotlin("jvm") version "2.0.21"
}

repositories {
  mavenCentral()
}

// Compile only the classes that need nothing from Android beyond the
// android.os.Handler / Looper stubs in src/stubs. Everything else in the
// module needs android.jar, the Flutter embedding or scout-android.
sourceSets {
  main {
    java {
      setSrcDirs(listOf("src/stubs/java"))
    }
    kotlin {
      setSrcDirs(listOf("../src/main/kotlin", "src/stubs/java"))
      include(
        "android/os/**",
        "com/base14/scout_flutter/AnrWatchdog.kt",
        "com/base14/scout_flutter/CrashReportFiles.kt",
        "com/base14/scout_flutter/ElfBuildId.kt",
        "com/base14/scout_flutter/ThreadDumpCollector.kt",
      )
    }
  }
  test {
    kotlin {
      setSrcDirs(listOf("../src/test/kotlin", "src/test/kotlin"))
    }
    resources {
      setSrcDirs(listOf("../src/test/resources"))
    }
  }
}

dependencies {
  // Real org.json: ThreadDumpCollector uses it, and android.jar's is a stub.
  implementation("org.json:json:20240303")
  testImplementation("junit:junit:4.13.2")
}

tasks.test {
  useJUnit()
  // Read by the source-scan guard tests.
  systemProperty("scout.pluginMainDir", file("../src/main").absolutePath)
  testLogging {
    events("passed", "failed", "skipped")
    exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
  }
}
