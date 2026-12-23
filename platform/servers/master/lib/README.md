# Shared jars

Jars copied into the `lib` folder of every Tomcat instance, for example the JDBC driver of your database or a JMS client.
Only `*.jar` files are used. A cluster can have its own `lib` folder in `servers\levels\<cluster>\lib`, which replaces this one completely.
