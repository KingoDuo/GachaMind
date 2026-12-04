// AWS 쪽 상태를 그대로(JSON) 떠서 이벤트로 남긴다. 테스트 시작/끝에 찍어 두면
// "그때 인스턴스가 몇 대, 어느 AZ 였고, 태스크가 몇 개 떠 있었나"를 나중에 결과와 같이 볼 수 있다.
// 읽기 전용 호출만 한다.

import { execFile } from "node:child_process";
import { promisify } from "node:util";

const run = promisify(execFile);
const REGION = process.env.AWS_REGION ?? "ap-northeast-2";
const CLUSTER = "gachamind";

async function aws(...args) {
  try {
    const { stdout } = await run("aws", [...args, "--region", REGION, "--output", "json"], { maxBuffer: 32 << 20 });
    return stdout.trim() ? JSON.parse(stdout) : null;
  } catch (err) {
    return { error: String(err.stderr || err.message).trim().split("\n").pop() };
  }
}

export async function snapshotAws() {
  const [instances, asgs, lbs, tgs, serviceArns] = await Promise.all([
    aws("ec2", "describe-instances", "--filters", "Name=tag:Name,Values=gachamind-*",
      "Name=instance-state-name,Values=pending,running,stopping,stopped"),
    aws("autoscaling", "describe-auto-scaling-groups"),
    aws("elbv2", "describe-load-balancers", "--names", "gachamind"),
    aws("elbv2", "describe-target-groups", "--names", "gachamind-web", "gachamind-gs-gateway"),
    aws("ecs", "list-services", "--cluster", CLUSTER),
  ]);

  const ec2 = (instances?.Reservations ?? []).flatMap((r) => r.Instances).map((i) => ({
    id: i.InstanceId,
    name: i.Tags?.find((t) => t.Key === "Name")?.Value ?? null,
    type: i.InstanceType,
    az: i.Placement?.AvailabilityZone,
    subnet: i.SubnetId,
    state: i.State?.Name,
    private_ip: i.PrivateIpAddress ?? null,
    public_ip: i.PublicIpAddress ?? null,
    launched_at: i.LaunchTime,
  }));

  const asg = (asgs?.AutoScalingGroups ?? [])
    .filter((g) => g.AutoScalingGroupName.startsWith("gachamind"))
    .map((g) => ({
      name: g.AutoScalingGroupName,
      min: g.MinSize,
      max: g.MaxSize,
      desired: g.DesiredCapacity,
      azs: g.AvailabilityZones,
      instances: g.Instances.map((i) => ({ id: i.InstanceId, az: i.AvailabilityZone, lifecycle: i.LifecycleState, health: i.HealthStatus })),
    }));

  const targets = [];
  for (const tg of tgs?.TargetGroups ?? []) {
    const h = await aws("elbv2", "describe-target-health", "--target-group-arn", tg.TargetGroupArn);
    targets.push({
      target_group: tg.TargetGroupName,
      targets: (h?.TargetHealthDescriptions ?? []).map((d) => ({
        id: d.Target.Id,
        port: d.Target.Port,
        az: d.Target.AvailabilityZone ?? null,
        state: d.TargetHealth.State,
        reason: d.TargetHealth.Reason ?? null,
      })),
    });
  }

  let services = [];
  const arns = serviceArns?.serviceArns ?? [];
  for (let i = 0; i < arns.length; i += 10) {
    const d = await aws("ecs", "describe-services", "--cluster", CLUSTER, "--services", ...arns.slice(i, i + 10));
    services = services.concat(
      (d?.services ?? []).map((s) => ({
        name: s.serviceName,
        desired: s.desiredCount,
        running: s.runningCount,
        pending: s.pendingCount,
        task_definition: s.taskDefinition.split("/").pop(),
        rollout: s.deployments?.[0]?.rolloutState ?? null,
      })),
    );
  }

  return {
    lb: lbs?.LoadBalancers?.[0]
      ? { dns: lbs.LoadBalancers[0].DNSName, state: lbs.LoadBalancers[0].State.Code, azs: lbs.LoadBalancers[0].AvailabilityZones.map((z) => z.ZoneName) }
      : null,
    ec2,
    asg,
    targets,
    services: services.sort((a, b) => a.name.localeCompare(b.name)),
  };
}
