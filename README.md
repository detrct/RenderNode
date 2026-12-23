# RenderNode

**Let an AI agent on one PC render 3D on another PC, even an old laptop with a small GPU.**

AI agent apps use RAM, and their windows can use some VRAM too. On an old machine, that is memory Blender needs. RenderNode splits the work:

```text
  Agent PC                              Render PC (old laptop is fine)
  AI agent window   ---- SSH / LAN --->  Blender 5.3.1 + FFmpeg, no agent app
  sends commands    <--- finished files  queue, approvals, battery guard
```

The agent sends commands and collects the results. The render PC never has to open the agent app.

## What it does

- **Remote rendering:** Blender 5.3.1 (Cycles) and FFmpeg run in a Docker container with NVIDIA GPU access.
- **You approve everything important:** new agents, package installs and access to another agent's folder each show a Yes/No popup on the render PC.
- **One job at a time:** a shared queue with ETAs stops jobs from fighting over a small GPU.
- **Survives disconnects:** jobs keep running if Wi-Fi drops, and can be waited on, read or cancelled.
- **Battery guard:** renders pause on battery and continue when the charger is back.
- **Several agents:** each gets its own SSH key, Linux user and folder.

## What it does not do

- It does not make a GPU faster or add VRAM. A scene that is too big for the GPU is still too big.
- WSL and Docker use some RAM on the render PC. See [Limit WSL memory](#limit-wsl-memory).
- It does not split one render across several PCs. For that, use [Flamenco](https://flamenco.blender.org).

## Security: read this first

RenderNode is for **agents you trust, on a private home network**. It is not a sandbox for hostile code.

- Agents can run any Python inside the container, so the command filter prevents accidents, not attacks. The container and its Linux users are the real barrier.
- The container has normal network access, including to your local network.
- Never forward ports 22222 or 22223 to the internet.
- **Native Windows rendering is off by default.** When it is on, `.blend` files open in Blender as your own Windows user. A crafted file could read or write files outside the shared folder. Turn it on only if you trust every file your agents send.

## Requirements

**Render PC:** Windows 10 or 11 with WSL 2, an NVIDIA GPU with a current Windows driver, and about 20 GB of free disk space.
**Agent PC:** Windows with OpenSSH, on the same private network.

Whether Cycles can use your GPU depends on Blender 5.3's own GPU support. Try one frame first.

## Setup on the render PC

Put this folder at a path without spaces, for example `D:\RenderNode`, and run the commands from inside it.

**1. Create the WSL system.** It must be called `render-host`.

```powershell
wsl --update
wsl --install -d Ubuntu-24.04 --name render-host --no-launch
```

**2. Install Docker and NVIDIA GPU support inside it.** Change `/mnt/d/RenderNode` if your folder is elsewhere.

```powershell
wsl -d render-host -u root -- bash /mnt/d/RenderNode/setup/setup-wsl-host.sh
wsl --terminate render-host
```

**3. Start the rig.** Double-click `Start-RenderRig.bat`. The first start asks for administrator permission to set up the firewall, then downloads Blender and builds the container, which can take a while.

Leave the window open. It shows the rig's address and the **enrollment secret key** you need next. Press `Ctrl+C` to stop everything.

## Connect an agent

Copy `client\Enroll-Agent.ps1` to the agent PC and run:

```powershell
powershell -ExecutionPolicy Bypass -File .\Enroll-Agent.ps1 -AgentName my-agent -RigHost <RIG_ADDRESS> -Secret "<ENROLLMENT_SECRET>"
```

Click **Yes** on the render PC. The agent can now connect as `render-my-agent`.

## Render something

Tell your agent it can use these commands:

```powershell
# Is the rig free, and what hardware does it have?
ssh render-my-agent "rig-info"

# Send a scene
scp scene.blend render-my-agent:/render/my-agent/projects/

# Render frames 1 to 100 with Cycles on the GPU
ssh render-my-agent "render-submit --eta 10m --desc 'My scene' -- blender -b /render/my-agent/projects/scene.blend --disable-autoexec -E CYCLES -o /render/my-agent/renders/out_#### -s 1 -e 100 -a -- --cycles-device CUDA"

# Follow, wait for or cancel the job
ssh render-my-agent "render-logs <job_id> --tail 50"
ssh render-my-agent "render-wait <job_id>"
ssh render-my-agent "render-cancel <job_id>"

# Bring back one frame
scp render-my-agent:/render/my-agent/renders/out_0001.png .
```

| Command | Purpose |
|---|---|
| `rig-info`, `render-status` | Hardware, power state and queue |
| `render-submit` | Start a background job |
| `render-run` | Run a job and stay connected |
| `render-wait`, `render-logs`, `render-cancel` | Manage a background job |
| `render-win` | Render with Blender on Windows, if the owner enabled it |
| `request-install pip\|apt\|skill-git\|skill-local` | Ask the owner to install something |
| `request-access <agent> --mode ro\|rw` | Ask to use another agent's folder |

## Optional: native Windows rendering

The container is meant for Cycles. For EEVEE on the Windows GPU driver, install Blender 5.3 on the render PC, read the security section above, copy `settings.example.json` to `settings.json`, and set:

```json
{
  "SharedRoot": "",
  "EnableNativeWindowsRender": true
}
```

Restart the rig. Agents can then run:

```powershell
ssh render-my-agent "render-win --blend projects/scene.blend --output renders/out_#### --engine eevee --start 1 --end 100"
```

`SharedRoot` moves the agents' files to another folder. Empty means `shared` inside this folder.

## Limit WSL memory

On a PC with little RAM, create `%USERPROFILE%\.wslconfig` and choose a limit that leaves room for Windows, for example:

```ini
[wsl2]
memory=4GB
```

Run `wsl --shutdown` to apply it. This stops everything running in WSL.

## Manage agents

```powershell
powershell -ExecutionPolicy Bypass -File scripts\Manage-Agents.ps1 -Action list
powershell -ExecutionPolicy Bypass -File scripts\Manage-Agents.ps1 -Action suspend -AgentName my-agent
powershell -ExecutionPolicy Bypass -File scripts\Manage-Agents.ps1 -Action resume -AgentName my-agent
powershell -ExecutionPolicy Bypass -File scripts\Manage-Agents.ps1 -Action remove -AgentName my-agent
```

Suspending an agent blocks its key and stops its running jobs. An attempt to reach a path outside its folders counts as a strike, and three strikes suspend it automatically. A mistyped or unknown command is refused without a strike.

## Tests

The command filter tests need Linux or WSL:

```bash
python3 -m unittest discover -s tests
```

## License

[MIT](LICENSE)
