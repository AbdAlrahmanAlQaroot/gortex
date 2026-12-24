#!/bin/bash
# The Java compiler says where every call of a project goes. Its last step, the flow analysis, fails on the Spring Framework when libraries are missing.
# Does it work without that step, and does the answer for two small projects stay the same?
set -uo pipefail
W=/mnt/judge
[ "$(df --output=avail / | tail -1)" -gt "$(df --output=avail /mnt 2>/dev/null | tail -1 || echo 0)" ] && W=/judge
sudo mkdir -p $W/old $W/new $W/jars && sudo chown -R "$(id -u)" $W || exit 1
cat > $W/old/Truth.java <<'END'
import com.sun.source.tree.*;
import com.sun.source.util.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import javax.lang.model.element.*;
import javax.lang.model.type.TypeKind;
import javax.tools.*;

/** Writes where every call in the Java sources of a folder goes, as the Java compiler sees it. */
public class Truth {
  static Path root;
  static Trees trees;
  static SourcePositions positions;
  static final Map<Element, String> places = new HashMap<>();
  static int errors, calls;

  static String place(Element e) {
    String known = places.get(e);
    if (known != null) return known;
    String at = "ext";
    TreePath p = trees.getPath(e);
    if (p != null) {
      CompilationUnitTree unit = p.getCompilationUnit();
      long start = positions.getStartPosition(unit, p.getLeaf());
      at = start < 0 ? "?" : file(unit) + ":" + unit.getLineMap().getLineNumber(start);
    } else {
      // Something that the compiler adds to a class of the project, such as values() of an enum, has no place of its own.
      for (Element c = e.getEnclosingElement(); c != null; c = c.getEnclosingElement()) {
        if (trees.getPath(c) != null) { at = "?"; break; }
      }
    }
    places.put(e, at);
    return at;
  }

  static String file(CompilationUnitTree unit) {
    return root.relativize(Paths.get(unit.getSourceFile().toUri())).toString();
  }

  static boolean unclear(Element e) {
    return e == null || e.asType() == null || e.asType().getKind() == TypeKind.ERROR;
  }

  static void write(PrintWriter out, CompilationUnitTree unit, Tree call, Tree named, String name, Set<String> to) {
    LineMap lines = unit.getLineMap();
    long first = positions.getStartPosition(unit, call), last = positions.getEndPosition(unit, named);
    if (first < 0 || last < 0) return;
    calls++;
    out.println("{\"f\":\"" + file(unit) + "\",\"l\":" + lines.getLineNumber(first) + ",\"n\":" + lines.getLineNumber(last) + ",\"m\":\"" + name
        + "\",\"d\":[" + to.stream().map(x -> "\"" + x + "\"").collect(Collectors.joining(",")) + "]}");
  }

  public static void main(String[] a) throws Exception {
    root = Paths.get(a[0]).toRealPath();
    JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
    StandardJavaFileManager files = compiler.getStandardFileManager(null, null, StandardCharsets.UTF_8);
    List<File> sources;
    try (Stream<Path> s = Files.walk(root)) {
      sources = s.filter(p -> p.toString().endsWith(".java") && !p.endsWith("module-info.java") && !p.toString().matches(".*/java[0-9]+/.*")).map(Path::toFile).sorted().collect(Collectors.toList());
    }
    DiagnosticListener<JavaFileObject> note = d -> { if (d.getKind() == Diagnostic.Kind.ERROR) errors++; };
    JavacTask task = (JavacTask) compiler.getTask(new PrintWriter(Writer.nullWriter()), files, note,
        List.of("-proc:none", "-nowarn", "-XDshould-stop.ifError=FLOW", "-Xmaxerrs", "100000", "-classpath", a[2].isEmpty() ? root.toString() : a[2]), null, files.getJavaFileObjectsFromFiles(sources));
    Iterable<? extends CompilationUnitTree> units = task.parse();
    task.analyze();
    trees = Trees.instance(task);
    positions = trees.getSourcePositions();
    try (PrintWriter out = new PrintWriter(Files.newBufferedWriter(Paths.get(a[1])))) {
      for (CompilationUnitTree unit : units) {
        new TreePathScanner<Void, Void>() {
          @Override public Void visitMethodInvocation(MethodInvocationTree n, Void v) {
            ExpressionTree s = n.getMethodSelect();
            Element e = trees.getElement(new TreePath(getCurrentPath(), s));
            String name = s instanceof MemberSelectTree ? ((MemberSelectTree) s).getIdentifier().toString() : s.toString();
            Set<String> to = new TreeSet<>();
            if (unclear(e)) {
              to.add("?");
            } else {
              to.add(place(e));
              if (e.getKind() == ElementKind.CONSTRUCTOR) {  // this(...) or super(...)
                name = e.getEnclosingElement().getSimpleName().toString();
                to.add(place(e.getEnclosingElement()));
              }
            }
            write(out, unit, n, s, name, to);
            return super.visitMethodInvocation(n, v);
          }

          @Override public Void visitNewClass(NewClassTree n, Void v) {
            Tree id = n.getIdentifier();
            while (id instanceof ParameterizedTypeTree || id instanceof AnnotatedTypeTree) {
              id = id instanceof ParameterizedTypeTree ? ((ParameterizedTypeTree) id).getType() : ((AnnotatedTypeTree) id).getUnderlyingType();
            }
            Element type = trees.getElement(new TreePath(getCurrentPath(), id)), made = trees.getElement(getCurrentPath());
            String name = id instanceof MemberSelectTree ? ((MemberSelectTree) id).getIdentifier().toString() : id.toString();
            Set<String> to = new TreeSet<>();
            to.add(unclear(type) ? "?" : place(type));
            if (!unclear(type) && !unclear(made) && type.equals(made.getEnclosingElement())) to.add(place(made));
            write(out, unit, n, id, name, to);
            return super.visitNewClass(n, v);
          }
        }.scan(unit, null);
      }
    }
    System.out.println(sources.size() + " Java files, " + calls + " calls, " + errors + " errors of the compiler");
  }
}
END
cat > $W/new/Truth.java <<'END'
import com.sun.source.tree.*;
import com.sun.source.util.*;
import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.stream.*;
import javax.lang.model.element.*;
import javax.lang.model.type.TypeKind;
import javax.tools.*;

/** Writes where every call in the Java sources of a folder goes, as the Java compiler sees it. */
public class Truth {
  static Path root;
  static Trees trees;
  static SourcePositions positions;
  static final Map<Element, String> places = new HashMap<>();
  static int errors, calls;

  static String place(Element e) {
    String known = places.get(e);
    if (known != null) return known;
    String at = "ext";
    TreePath p = trees.getPath(e);
    if (p != null) {
      CompilationUnitTree unit = p.getCompilationUnit();
      long start = positions.getStartPosition(unit, p.getLeaf());
      at = start < 0 ? "?" : file(unit) + ":" + unit.getLineMap().getLineNumber(start);
    } else {
      // Something that the compiler adds to a class of the project, such as values() of an enum, has no place of its own.
      for (Element c = e.getEnclosingElement(); c != null; c = c.getEnclosingElement()) {
        if (trees.getPath(c) != null) { at = "?"; break; }
      }
    }
    places.put(e, at);
    return at;
  }

  static String file(CompilationUnitTree unit) {
    return root.relativize(Paths.get(unit.getSourceFile().toUri())).toString();
  }

  static boolean unclear(Element e) {
    return e == null || e.asType() == null || e.asType().getKind() == TypeKind.ERROR;
  }

  static void write(PrintWriter out, CompilationUnitTree unit, Tree call, Tree named, String name, Set<String> to) {
    LineMap lines = unit.getLineMap();
    long first = positions.getStartPosition(unit, call), last = positions.getEndPosition(unit, named);
    if (first < 0 || last < 0) return;
    calls++;
    out.println("{\"f\":\"" + file(unit) + "\",\"l\":" + lines.getLineNumber(first) + ",\"n\":" + lines.getLineNumber(last) + ",\"m\":\"" + name
        + "\",\"d\":[" + to.stream().map(x -> "\"" + x + "\"").collect(Collectors.joining(",")) + "]}");
  }

  public static void main(String[] a) throws Exception {
    root = Paths.get(a[0]).toRealPath();
    JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
    StandardJavaFileManager files = compiler.getStandardFileManager(null, null, StandardCharsets.UTF_8);
    List<File> sources;
    try (Stream<Path> s = Files.walk(root)) {
      sources = s.filter(p -> p.toString().endsWith(".java") && !p.endsWith("module-info.java") && !p.toString().matches(".*/java[0-9]+/.*")).map(Path::toFile).sorted().collect(Collectors.toList());
    }
    DiagnosticListener<JavaFileObject> note = d -> { if (d.getKind() == Diagnostic.Kind.ERROR) errors++; };
    JavacTask task = (JavacTask) compiler.getTask(new PrintWriter(Writer.nullWriter()), files, note,
        List.of("-proc:none", "-nowarn", "-XDshould-stop.ifError=ATTR", "-XDshould-stop.ifNoError=ATTR", "-Xmaxerrs", "100000", "-classpath", a[2].isEmpty() ? root.toString() : a[2]), null, files.getJavaFileObjectsFromFiles(sources));
    Iterable<? extends CompilationUnitTree> units = task.parse();
    task.analyze();
    trees = Trees.instance(task);
    positions = trees.getSourcePositions();
    try (PrintWriter out = new PrintWriter(Files.newBufferedWriter(Paths.get(a[1])))) {
      for (CompilationUnitTree unit : units) {
        new TreePathScanner<Void, Void>() {
          @Override public Void visitMethodInvocation(MethodInvocationTree n, Void v) {
            ExpressionTree s = n.getMethodSelect();
            Element e = trees.getElement(new TreePath(getCurrentPath(), s));
            String name = s instanceof MemberSelectTree ? ((MemberSelectTree) s).getIdentifier().toString() : s.toString();
            Set<String> to = new TreeSet<>();
            if (unclear(e)) {
              to.add("?");
            } else {
              to.add(place(e));
              if (e.getKind() == ElementKind.CONSTRUCTOR) {  // this(...) or super(...)
                name = e.getEnclosingElement().getSimpleName().toString();
                to.add(place(e.getEnclosingElement()));
              }
            }
            write(out, unit, n, s, name, to);
            return super.visitMethodInvocation(n, v);
          }

          @Override public Void visitNewClass(NewClassTree n, Void v) {
            Tree id = n.getIdentifier();
            while (id instanceof ParameterizedTypeTree || id instanceof AnnotatedTypeTree) {
              id = id instanceof ParameterizedTypeTree ? ((ParameterizedTypeTree) id).getType() : ((AnnotatedTypeTree) id).getUnderlyingType();
            }
            Element type = trees.getElement(new TreePath(getCurrentPath(), id)), made = trees.getElement(getCurrentPath());
            String name = id instanceof MemberSelectTree ? ((MemberSelectTree) id).getIdentifier().toString() : id.toString();
            Set<String> to = new TreeSet<>();
            to.add(unclear(type) ? "?" : place(type));
            if (!unclear(type) && !unclear(made) && type.equals(made.getEnclosingElement())) to.add(place(made));
            write(out, unit, n, id, name, to);
            return super.visitNewClass(n, v);
          }
        }.scan(unit, null);
      }
    }
    System.out.println(sources.size() + " Java files, " + calls + " calls, " + errors + " errors of the compiler");
  }
}
END
cat > $W/jars.txt <<'END'
org/assertj/assertj-core/3.26.3/assertj-core-3.26.3.jar
org/junit/jupiter/junit-jupiter-api/5.11.3/junit-jupiter-api-5.11.3.jar
org/junit/jupiter/junit-jupiter-params/5.11.3/junit-jupiter-params-5.11.3.jar
org/junit/jupiter/junit-jupiter-engine/5.11.3/junit-jupiter-engine-5.11.3.jar
org/junit/platform/junit-platform-commons/1.11.3/junit-platform-commons-1.11.3.jar
org/junit/platform/junit-platform-engine/1.11.3/junit-platform-engine-1.11.3.jar
org/junit/platform/junit-platform-launcher/1.11.3/junit-platform-launcher-1.11.3.jar
org/junit/platform/junit-platform-testkit/1.11.3/junit-platform-testkit-1.11.3.jar
org/junit/platform/junit-platform-suite-api/1.11.3/junit-platform-suite-api-1.11.3.jar
org/opentest4j/opentest4j/1.3.0/opentest4j-1.3.0.jar
org/apiguardian/apiguardian-api/1.1.2/apiguardian-api-1.1.2.jar
junit/junit/4.13.2/junit-4.13.2.jar
org/testng/testng/7.10.2/testng-7.10.2.jar
org/hamcrest/hamcrest/2.2/hamcrest-2.2.jar
org/awaitility/awaitility/4.2.2/awaitility-4.2.2.jar
org/mockito/mockito-core/5.14.2/mockito-core-5.14.2.jar
org/mockito/mockito-junit-jupiter/5.14.2/mockito-junit-jupiter-5.14.2.jar
io/mockk/mockk-jvm/1.13.4/mockk-jvm-1.13.4.jar
jakarta/servlet/jakarta.servlet-api/6.0.0/jakarta.servlet-api-6.0.0.jar
jakarta/servlet/jsp/jakarta.servlet.jsp-api/3.1.0/jakarta.servlet.jsp-api-3.1.0.jar
jakarta/servlet/jsp/jstl/jakarta.servlet.jsp.jstl-api/3.0.0/jakarta.servlet.jsp.jstl-api-3.0.0.jar
jakarta/el/jakarta.el-api/5.0.0/jakarta.el-api-5.0.0.jar
jakarta/annotation/jakarta.annotation-api/2.1.1/jakarta.annotation-api-2.1.1.jar
jakarta/inject/jakarta.inject-api/2.0.1/jakarta.inject-api-2.0.1.jar
jakarta/enterprise/concurrent/jakarta.enterprise.concurrent-api/2.0.0/jakarta.enterprise.concurrent-api-2.0.0.jar
jakarta/ejb/jakarta.ejb-api/4.0.1/jakarta.ejb-api-4.0.1.jar
jakarta/jms/jakarta.jms-api/3.1.0/jakarta.jms-api-3.1.0.jar
jakarta/mail/jakarta.mail-api/2.1.0/jakarta.mail-api-2.1.0.jar
jakarta/persistence/jakarta.persistence-api/3.1.0/jakarta.persistence-api-3.1.0.jar
jakarta/transaction/jakarta.transaction-api/2.0.1/jakarta.transaction-api-2.0.1.jar
jakarta/resource/jakarta.resource-api/2.0.0/jakarta.resource-api-2.0.0.jar
jakarta/validation/jakarta.validation-api/3.0.2/jakarta.validation-api-3.0.2.jar
jakarta/websocket/jakarta.websocket-api/2.1.0/jakarta.websocket-api-2.1.0.jar
jakarta/websocket/jakarta.websocket-client-api/2.1.0/jakarta.websocket-client-api-2.1.0.jar
jakarta/xml/bind/jakarta.xml.bind-api/3.0.1/jakarta.xml.bind-api-3.0.1.jar
jakarta/xml/ws/jakarta.xml.ws-api/3.0.1/jakarta.xml.ws-api-3.0.1.jar
jakarta/faces/jakarta.faces-api/3.0.0/jakarta.faces-api-3.0.0.jar
jakarta/interceptor/jakarta.interceptor-api/2.0.1/jakarta.interceptor-api-2.0.1.jar
jakarta/ws/rs/jakarta.ws.rs-api/3.1.0/jakarta.ws.rs-api-3.1.0.jar
org/aspectj/aspectjweaver/1.9.22.1/aspectjweaver-1.9.22.1.jar
org/aspectj/aspectjrt/1.9.22.1/aspectjrt-1.9.22.1.jar
aopalliance/aopalliance/1.0/aopalliance-1.0.jar
org/reactivestreams/reactive-streams/1.0.4/reactive-streams-1.0.4.jar
io/projectreactor/reactor-core/3.7.0/reactor-core-3.7.0.jar
io/projectreactor/reactor-test/3.7.0/reactor-test-3.7.0.jar
io/projectreactor/netty/reactor-netty-core/1.2.0/reactor-netty-core-1.2.0.jar
io/projectreactor/netty/reactor-netty-http/1.2.0/reactor-netty-http-1.2.0.jar
io/projectreactor/tools/blockhound/1.0.8.RELEASE/blockhound-1.0.8.RELEASE.jar
io/reactivex/rxjava3/rxjava/3.1.9/rxjava-3.1.9.jar
io/smallrye/reactive/mutiny/1.10.0/mutiny-1.10.0.jar
io/netty/netty-common/4.1.115.Final/netty-common-4.1.115.Final.jar
io/netty/netty-buffer/4.1.115.Final/netty-buffer-4.1.115.Final.jar
io/netty/netty-transport/4.1.115.Final/netty-transport-4.1.115.Final.jar
io/netty/netty-handler/4.1.115.Final/netty-handler-4.1.115.Final.jar
io/netty/netty-codec/4.1.115.Final/netty-codec-4.1.115.Final.jar
io/netty/netty-codec-http/4.1.115.Final/netty-codec-http-4.1.115.Final.jar
io/netty/netty5-buffer/5.0.0.Alpha5/netty5-buffer-5.0.0.Alpha5.jar
io/micrometer/micrometer-observation/1.14.1/micrometer-observation-1.14.1.jar
io/micrometer/micrometer-observation-test/1.14.1/micrometer-observation-test-1.14.1.jar
io/micrometer/micrometer-commons/1.14.1/micrometer-commons-1.14.1.jar
io/micrometer/context-propagation/1.1.1/context-propagation-1.1.1.jar
com/fasterxml/jackson/core/jackson-databind/2.18.1/jackson-databind-2.18.1.jar
com/fasterxml/jackson/core/jackson-core/2.18.1/jackson-core-2.18.1.jar
com/fasterxml/jackson/core/jackson-annotations/2.18.1/jackson-annotations-2.18.1.jar
com/fasterxml/jackson/dataformat/jackson-dataformat-xml/2.18.1/jackson-dataformat-xml-2.18.1.jar
com/fasterxml/jackson/dataformat/jackson-dataformat-cbor/2.18.1/jackson-dataformat-cbor-2.18.1.jar
com/fasterxml/jackson/dataformat/jackson-dataformat-smile/2.18.1/jackson-dataformat-smile-2.18.1.jar
com/fasterxml/jackson/dataformat/jackson-dataformat-yaml/2.18.1/jackson-dataformat-yaml-2.18.1.jar
com/google/code/gson/gson/2.11.0/gson-2.11.0.jar
com/google/protobuf/protobuf-java/4.28.3/protobuf-java-4.28.3.jar
com/google/protobuf/protobuf-java-util/4.28.3/protobuf-java-util-4.28.3.jar
com/google/code/findbugs/jsr305/3.0.2/jsr305-3.0.2.jar
com/jayway/jsonpath/json-path/2.9.0/json-path-2.9.0.jar
com/rometools/rome/1.19.0/rome-1.19.0.jar
com/squareup/okhttp3/okhttp/3.14.9/okhttp-3.14.9.jar
com/squareup/okhttp3/mockwebserver/3.14.9/mockwebserver-3.14.9.jar
com/sun/mail/jakarta.mail/2.0.1/jakarta.mail-2.0.1.jar
com/thoughtworks/xstream/xstream/1.4.20/xstream-1.4.20.jar
com/thoughtworks/qdox/qdox/2.1.0/qdox-2.1.0.jar
com/github/ben-manes/caffeine/caffeine/3.1.8/caffeine-3.1.8.jar
com/h2database/h2/2.3.232/h2-2.3.232.jar
com/zaxxer/HikariCP/5.1.0/HikariCP-5.1.0.jar
commons-io/commons-io/2.15.0/commons-io-2.15.0.jar
commons-logging/commons-logging/1.3.4/commons-logging-1.3.4.jar
org/apache/commons/commons-pool2/2.9.0/commons-pool2-2.9.0.jar
org/apache/groovy/groovy/4.0.24/groovy-4.0.24.jar
org/apache/groovy/groovy-jsr223/4.0.24/groovy-jsr223-4.0.24.jar
org/apache/groovy/groovy-xml/4.0.24/groovy-xml-4.0.24.jar
org/apache/groovy/groovy-templates/4.0.24/groovy-templates-4.0.24.jar
org/apache/httpcomponents/client5/httpclient5/5.4.1/httpclient5-5.4.1.jar
org/apache/httpcomponents/core5/httpcore5/5.3.1/httpcore5-5.3.1.jar
org/apache/httpcomponents/core5/httpcore5-reactive/5.3.1/httpcore5-reactive-5.3.1.jar
org/apache/httpcomponents/httpclient/4.5.14/httpclient-4.5.14.jar
org/apache/httpcomponents/httpcore/4.4.16/httpcore-4.4.16.jar
org/apache/logging/log4j/log4j-api/2.21.1/log4j-api-2.21.1.jar
org/apache/derby/derby/10.16.1.1/derby-10.16.1.1.jar
org/apache/activemq/activemq-client/5.17.6/activemq-client-5.17.6.jar
org/apache/tomcat/embed/tomcat-embed-core/10.1.28/tomcat-embed-core-10.1.28.jar
org/apache/tomcat/embed/tomcat-embed-websocket/10.1.28/tomcat-embed-websocket-10.1.28.jar
org/apache/tomcat/tomcat-util/10.1.28/tomcat-util-10.1.28.jar
org/dom4j/dom4j/2.1.4/dom4j-2.1.4.jar
org/ehcache/ehcache/3.10.8/ehcache-3.10.8.jar
org/eclipse/jetty/jetty-server/12.0.15/jetty-server-12.0.15.jar
org/eclipse/jetty/jetty-client/12.0.15/jetty-client-12.0.15.jar
org/eclipse/jetty/jetty-http/12.0.15/jetty-http-12.0.15.jar
org/eclipse/jetty/jetty-io/12.0.15/jetty-io-12.0.15.jar
org/eclipse/jetty/jetty-util/12.0.15/jetty-util-12.0.15.jar
org/eclipse/persistence/org.eclipse.persistence.jpa/3.0.4/org.eclipse.persistence.jpa-3.0.4.jar
org/freemarker/freemarker/2.3.33/freemarker-2.3.33.jar
org/hibernate/hibernate-core-jakarta/5.6.15.Final/hibernate-core-jakarta-5.6.15.Final.jar
org/hibernate/hibernate-validator/7.0.5.Final/hibernate-validator-7.0.5.Final.jar
org/htmlunit/htmlunit/4.6.0/htmlunit-4.6.0.jar
org/htmlunit/htmlunit-core-js/4.6.0/htmlunit-core-js-4.6.0.jar
org/seleniumhq/selenium/htmlunit3-driver/4.26.0/htmlunit3-driver-4.26.0.jar
org/seleniumhq/selenium/selenium-api/4.26.0/selenium-api-4.26.0.jar
org/hsqldb/hsqldb/2.7.4/hsqldb-2.7.4.jar
org/jetbrains/kotlin/kotlin-stdlib/1.9.25/kotlin-stdlib-1.9.25.jar
org/jetbrains/kotlin/kotlin-reflect/1.9.25/kotlin-reflect-1.9.25.jar
org/jetbrains/kotlinx/kotlinx-coroutines-core-jvm/1.8.1/kotlinx-coroutines-core-jvm-1.8.1.jar
org/jetbrains/kotlinx/kotlinx-coroutines-reactor/1.8.1/kotlinx-coroutines-reactor-1.8.1.jar
org/jetbrains/kotlinx/kotlinx-serialization-core-jvm/1.6.3/kotlinx-serialization-core-jvm-1.6.3.jar
org/jetbrains/kotlinx/kotlinx-serialization-json-jvm/1.6.3/kotlinx-serialization-json-jvm-1.6.3.jar
org/mozilla/rhino/1.7.15/rhino-1.7.15.jar
org/ogce/xpp3/1.1.6/xpp3-1.1.6.jar
org/quartz-scheduler/quartz/2.3.2/quartz-2.3.2.jar
org/skyscreamer/jsonassert/1.5.3/jsonassert-1.5.3.jar
org/webjars/webjars-locator-lite/1.0.0/webjars-locator-lite-1.0.0.jar
org/xmlunit/xmlunit-assertj/2.10.0/xmlunit-assertj-2.10.0.jar
org/xmlunit/xmlunit-core/2.10.0/xmlunit-core-2.10.0.jar
org/xmlunit/xmlunit-matchers/2.10.0/xmlunit-matchers-2.10.0.jar
org/yaml/snakeyaml/2.3/snakeyaml-2.3.jar
org/codehaus/woodstox/stax2-api/4.2.2/stax2-api-4.2.2.jar
org/slf4j/slf4j-api/2.0.16/slf4j-api-2.0.16.jar
org/objenesis/objenesis/3.4/objenesis-3.4.jar
org/ow2/asm/asm/9.7.1/asm-9.7.1.jar
org/glassfish/tyrus/tyrus-container-servlet/2.1.3/tyrus-container-servlet-2.1.3.jar
javax/cache/cache-api/1.1.1/cache-api-1.1.1.jar
javax/money/money-api/1.1/money-api-1.1.jar
io/r2dbc/r2dbc-spi/1.0.0.RELEASE/r2dbc-spi-1.0.0.RELEASE.jar
io/r2dbc/r2dbc-spi-test/1.0.0.RELEASE/r2dbc-spi-test-1.0.0.RELEASE.jar
io/r2dbc/r2dbc-h2/1.0.0.RELEASE/r2dbc-h2-1.0.0.RELEASE.jar
io/rsocket/rsocket-core/1.1.3/rsocket-core-1.1.3.jar
io/rsocket/rsocket-transport-netty/1.1.3/rsocket-transport-netty-1.1.3.jar
io/undertow/undertow-core/2.3.18.Final/undertow-core-2.3.18.Final.jar
io/undertow/undertow-servlet/2.3.18.Final/undertow-servlet-2.3.18.Final.jar
org/openjdk/jmh/jmh-core/1.37/jmh-core-1.37.jar
org/jspecify/jspecify/1.0.0/jspecify-1.0.0.jar
joda-time/joda-time/2.12.7/joda-time-2.12.7.jar
org/jibx/jibx-run/1.3.3/jibx-run-1.3.3.jar
org/apache/poi/poi-ooxml/5.2.5/poi-ooxml-5.2.5.jar
org/apache/poi/poi/5.2.5/poi-5.2.5.jar
com/github/librepdf/openpdf/1.3.43/openpdf-1.3.43.jar
com/oracle/database/jdbc/ojdbc8/19.8.0.0/ojdbc8-19.8.0.0.jar
org/crac/crac/1.4.0/crac-1.4.0.jar
END
get() { git init -q "$W/$1" && (cd "$W/$1" && git fetch -q --no-tags --depth 1 "$2" "refs/tags/$3:refs/tags/$3" && git checkout -q "$3") || { echo "RESULT BAD fetch of $1"; exit 1; }; }
java -version 2>&1 | head -1
(cd $W/jars && xargs -P 8 -I '{}' curl -sfLO --retry 2 --max-time 120 'https://repo1.maven.org/maven2/{}' < $W/jars.txt); all=$(find $W/jars -name '*.jar' | paste -sd: -)
bad=0
judge() { # folder with the program, project, libraries
  local start=$SECONDS
  timeout 1200 java -Xmx10g -Xss256m "$W/$1/Truth.java" "$W/$2" "$W/$2.$1" "$3" > "$W/said" 2>&1; local code=$?
  echo "RESULT $2, $1 way: ended with $code after $((SECONDS - start)) s: $(grep -E 'Java files|Error' $W/said | head -2 | tr '\n' ' ' | cut -c1-300)"
  [ -s "$W/$2.$1" ] && python3 - "$W/$2.$1" "$2, $1 way" <<'PY'
import collections, json, sys
n = collections.Counter()
for line in open(sys.argv[1]):
    d = json.loads(line)['d']
    n['not resolved' if '?' in d else 'leaves the project' if d == ['ext'] else 'inside the project'] += 1
print('RESULT', sys.argv[2] + ':', dict(n))
PY
}
get gson https://github.com/google/gson gson-parent-2.11.0; get jsoup https://github.com/jhy/jsoup jsoup-1.18.1; get spring https://github.com/spring-projects/spring-framework v6.2.0
for p in gson jsoup; do
  (cd "$W/$p/$([ $p = gson ] && echo gson || echo .)" && timeout 300 mvn -q -B dependency:build-classpath -DincludeScope=test -Dmdep.outputFile="$W/classpath-$p") 2>&1 | tail -3
  for way in old new; do judge $way $p "$(cat "$W/classpath-$p" 2> /dev/null)"; done
  cmp "$W/$p.old" "$W/$p.new" && echo "RESULT $p: both ways give the same $(wc -l < "$W/$p.new") calls" || { echo "RESULT BAD $p: the two ways differ in $(diff "$W/$p.old" "$W/$p.new" | grep -c '^[<>]') lines"; bad=1; }
done
judge new spring "$all"
[ "$(wc -l < "$W/spring.new" 2> /dev/null || echo 0)" -gt 100000 ] || { echo "RESULT BAD spring: no answer"; bad=1; }
exit $bad
