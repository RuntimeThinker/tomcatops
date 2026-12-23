# Optional. Deploy needs no entry: the instance is the one the app runs on now, the cluster's only instance, or -Instance.
# Add an app here only to give it its own HealthPath, or to fix its instance. How: guide 7.3.
# Name = WAR name without .war = context path (order -> /order).
# HealthPath is optional; without it the instance HealthPath is checked after Tomcat reports the app deployed.
@{
    Apps = @(
        # @{ Name = 'order';   Instance = 'app'; HealthPath = '/order/actuator/health' }
        # @{ Name = 'billing'; Instance = 'app' }
    )
}
