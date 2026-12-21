plugins {
    // On the classpath so the subprojects block below can configure Kotlin
    // compile tasks; not applied to the root project itself.
    id("org.jetbrains.kotlin.android") apply false
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

// Must be registered before any project is evaluated (see
// evaluationDependsOn below) so it runs before AGP's own afterEvaluate
// callbacks, which are registered later while each plugin applies the Android
// plugin.
subprojects {
    afterEvaluate {
        val android = extensions.findByName("android") ?: return@afterEvaluate
        val androidMethods = android.javaClass.methods

        // Flutter plugins pin old SDK levels in their own build scripts
        // (flutter_secure_storage 34, file_picker 34, ...), which AGP 9
        // rejects: every module must compile against the same platform as the
        // app, and flutter_local_notifications needs 37. Force the app's
        // compileSdk onto every module. Reflection keeps this working across
        // AGP DSL versions.
        androidMethods
            .firstOrNull { method ->
                method.name in setOf("setCompileSdk", "setCompileSdkVersion") &&
                    method.parameterTypes.size == 1 &&
                    method.parameterTypes[0] == Int::class.javaPrimitiveType
            }
            ?.invoke(android, 37)

        // Align Java on JVM 17, the target the app module uses; plugins still
        // declare Java 8/11, and AGP builds reject a mix with Kotlin's target.
        androidMethods
            .firstOrNull { it.name == "getCompileOptions" }
            ?.invoke(android)
            ?.let { compileOptions ->
                compileOptions.javaClass.methods
                    .firstOrNull { it.name == "setSourceCompatibility" }
                    ?.invoke(compileOptions, JavaVersion.VERSION_17)
                compileOptions.javaClass.methods
                    .firstOrNull { it.name == "setTargetCompatibility" }
                    ?.invoke(compileOptions, JavaVersion.VERSION_17)
            }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// Kotlin compile tasks are configured by the Kotlin plugin in its own
// afterEvaluate, so align their JVM target after every project is evaluated.
gradle.projectsEvaluated {
    subprojects {
        tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>().configureEach {
            compilerOptions {
                jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
            }
        }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
