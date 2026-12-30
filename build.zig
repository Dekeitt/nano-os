const std = @import("std");

pub fn build(b: *std.Build) void {
    const user_query: std.Target.Query = .{
        .cpu_arch = .aarch64,
        .os_tag = .freestanding,
        .abi = .none,
        .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.cortex_a53 },
    };
    // Hasta activar la MMU la RAM es Device y un acceso desalineado aborta en
    // hardware: el compilador no debe emitirlos. EL0 siempre tiene la MMU activa.
    // Sin SIMD en el kernel, una excepción no tiene que guardar 32 registros q.
    var kernel_query = user_query;
    kernel_query.cpu_features_add = std.Target.aarch64.featureSet(&.{.strict_align});
    kernel_query.cpu_features_sub = std.Target.aarch64.featureSet(&.{ .fp_armv8, .neon, .crypto, .aes, .sha2 });
    const target = b.resolveTargetQuery(kernel_query);
    const user_target = b.resolveTargetQuery(user_query);
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Modo de compilación (por defecto ReleaseSmall)") orelse .ReleaseSmall;

    const compute_benchmark = b.option(bool, "compute-benchmark", "Experimental EL0 compute demo") orelse false;
    const gpu_optimized = b.option(bool, "gpu-optimized", "Daño gráfico preciso en escritorio persistente") orelse true;
    const gpu_benchmark = b.option(bool, "gpu-benchmark", "Instrumentar raster y transferencias GPU") orelse false;
    const gpu_irq = b.option(bool, "gpu-irq", "Espera GPU por IRQ con plazo en escritorio persistente") orelse true;
    const gpu_wait_benchmark = b.option(bool, "gpu-wait-benchmark", "Instrumentar espera de cada comando GPU") orelse false;
    const gpu_timeout_probe = b.option(bool, "gpu-timeout-probe", "Probe GPU: publicar transferencia sin notificar") orelse false;
    if (gpu_timeout_probe and !gpu_irq) @panic("gpu-timeout-probe requires gpu-irq");
    const block_irq = b.option(bool, "block-irq", "Esperar VirtIO Block mediante IRQ y plazo en escritorio persistente") orelse true;
    const block_benchmark = b.option(bool, "block-benchmark", "Instrumentar espera de bloque") orelse false;
    const block_timeout_probe = b.option(bool, "block-timeout-probe", "Prueba aislada: publicar una lectura sin notificar el dispositivo") orelse false;
    if (block_timeout_probe and !block_irq) @panic("block-timeout-probe requires block-irq");
    const idle_tickless = b.option(bool, "idle-tickless", "Suspender tick periódico durante reposo del escritorio IRQ") orelse true;
    const idle_benchmark = b.option(bool, "idle-benchmark", "Instrumentar reposo y comprobar preempción EL0") orelse false;
    const input_irq = b.option(bool, "input-irq", "Entrada por IRQ en escritorio persistente") orelse true;
    const input_benchmark = b.option(bool, "input-benchmark", "Instrumentar entrada y presentación para A/B") orelse false;
    const storage_benchmark = b.option(bool, "storage-benchmark", "Instrumentar solo el perfil FAT16 para el benchmark A/B") orelse false;
    const reclaim_boot = b.option(bool, "reclaim-boot", "Reutilizar el hueco DTB del arranque directo QEMU") orelse true;
    const boot_benchmark = b.option(bool, "boot-benchmark", "Medir la construcción de tablas iniciales") orelse false;
    // El memset de compiler_rt en Small escribe byte a byte; mem.S, bloques de 64 B.
    const mem_asm = b.option(bool, "mem-asm", "memset/memcpy por bloques en ensamblador; false usa compiler_rt (referencia A/B)") orelse true;
    const boot_map_bitmap = b.option(bool, "boot-map-bitmap", "Comprobar continuidad y reservas por palabras del bitmap") orelse true;
    const preempt_probe = b.option(bool, "preempt-probe", "La calculadora espera un tick al arrancar para forzar una preempción (autoprueba)") orelse (!input_irq or idle_benchmark);
    const symbols = b.option(bool, "symbols", "Conservar símbolos del kernel para perfilar o desensamblar") orelse false;
    const base = Base{ .target = target, .optimize = optimize, .boot = .{
        .reclaim_boot = reclaim_boot,
        .boot_benchmark = boot_benchmark,
        .boot_map_bitmap = boot_map_bitmap,
    } };
    const kernel = makeKernel(b, base, "nano.elf", .{});
    const probe_kernel = makeKernel(b, base, "nano-probe.elf", .{ .probes = true });
    // Compilar un ELF de usuario real, independiente del kernel.
    const app = makeApp(b, user_target);
    const embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    embed.addArtifactArg(app);
    probe_kernel.root_module.addAssemblyFile(embed.addOutputFileArg("process_image.S"));
    b.installArtifact(kernel);
    const shell_kernel = makeKernel(b, base, "nano-shell.elf", .{ .shell = true });
    for ([_]struct { name: []const u8, source: []const u8, symbol: []const u8 }{
        .{ .name = "shell", .source = "apps/shell/main.zig", .symbol = "nano_shell_image" },
        .{ .name = "demo", .source = "apps/demo/main.zig", .symbol = "nano_demo_image" },
    }) |program| {
        const bench_demo = compute_benchmark and std.mem.eql(u8, program.name, "demo");
        const image = makeProgram(b, user_target, program.name, if (bench_demo) "benchmarks/nano_el0/main.zig" else program.source, b.path("apps/shell/linker.ld"));
        if (bench_demo) image.root_module.addAssemblyFile(b.path("benchmarks/baremetal/work.S"));
        const embed_program = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
        embed_program.addArtifactArg(image);
        const assembly = embed_program.addOutputFileArg("image.S");
        embed_program.addArg(program.symbol);
        shell_kernel.root_module.addAssemblyFile(assembly);
    }
    const ipc_kernel = makeKernel(b, base, "nano-ipc.elf", .{ .ipc = true });
    const ipc_app = makeProgram(b, user_target, "ipc", "apps/ipc/main.zig", b.path("apps/shell/linker.ld"));
    ipc_app.root_module.addAssemblyFile(b.path("apps/ipc/simd.S"));
    const ipc_embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    ipc_embed.addArtifactArg(ipc_app);
    const ipc_assembly = ipc_embed.addOutputFileArg("ipc_image.S");
    ipc_embed.addArg("nano_ipc_image");
    ipc_kernel.root_module.addAssemblyFile(ipc_assembly);
    const ipc_install = b.addInstallArtifact(ipc_kernel, .{});
    b.step("ipc-image", "Instalar el kernel de IPC experimental").dependOn(&ipc_install.step);
    const gfx_kernel = makeKernel(b, base, "nano-gfx.elf", .{ .graphics = true });
    const gfx_install = b.addInstallArtifact(gfx_kernel, .{});
    b.step("graphics-image", "Instalar el kernel gráfico de demostración").dependOn(&gfx_install.step);
    const gfx_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-gpu-device",
        "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    gfx_run.addArtifactArg(gfx_kernel);
    gfx_run.stdio = .inherit;
    b.step("graphics", "Mostrar la escena original NanoOS con VirtIO GPU").dependOn(&gfx_run.step);
    const desktop_kernel = makeKernel(b, base, "nano-desktop.elf", .{ .graphics = true, .desktop = true });
    const desktop_app = makeProgram(b, user_target, "desktop", "apps/desktop/main.zig", b.path("apps/shell/linker.ld"));
    const desktop_embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    desktop_embed.addArtifactArg(desktop_app);
    const desktop_assembly = desktop_embed.addOutputFileArg("desktop_image.S");
    desktop_embed.addArg("nano_desktop_image");
    desktop_kernel.root_module.addAssemblyFile(desktop_assembly);
    const desktop_install = b.addInstallArtifact(desktop_kernel, .{});
    b.step("desktop-image", "Instalar el kernel con compositor EL0").dependOn(&desktop_install.step);
    const desktop_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-gpu-device",
        "-device", "virtio-keyboard-device", "-device", "virtio-mouse-device",
        "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    desktop_run.addArtifactArg(desktop_kernel);
    desktop_run.stdio = .inherit;
    b.step("desktop", "Arrancar el escritorio NanoOS").dependOn(&desktop_run.step);
    const apps_kernel = makeKernel(b, base, "nano-apps.elf", .{ .graphics = true, .desktop = true, .apps = true });
    const persistent_features = Features{
        .graphics = true,
        .desktop = true,
        .apps = true,
        .apps_disk = true,
        .input_irq = input_irq,
        .input_benchmark = input_benchmark,
        .gpu_optimized = gpu_optimized,
        .gpu_benchmark = gpu_benchmark,
        .idle_tickless = idle_tickless and input_irq,
        .idle_benchmark = idle_benchmark and input_irq,
        .block_irq = block_irq,
        .block_benchmark = block_benchmark,
        .block_timeout_probe = block_timeout_probe,
        .gpu_irq = gpu_irq,
        .gpu_wait_benchmark = gpu_wait_benchmark,
        .gpu_timeout_probe = gpu_timeout_probe,
    };
    const persistent_kernel = makeKernel(b, base, "nano-persistent.elf", persistent_features);
    // El mismo escritorio para máquinas con menos de 1 MiB de RAM.
    var low_base = base;
    low_base.boot.kernel_base = low_kernel_base;
    const low_kernel = makeKernel(b, low_base, "nano-persistent-low.elf", persistent_features);
    // Y para muy poca memoria: 16 KiB menos a cambio de más órdenes a la GPU.
    var tiny_features = persistent_features;
    tiny_features.strip_rows = 11;
    const tiny_kernel = makeKernel(b, low_base, "nano-persistent-tiny.elf", tiny_features);
    // Solo para pruebas: la calculadora puede dejar de bloquearse (tests/busy_smoke.py).
    const busy_kernel = makeKernel(b, base, "nano-persistent-busy.elf", persistent_features);
    for ([_]*std.Build.Step.Compile{ apps_kernel, persistent_kernel }, 0..) |profile, mode| {
        const persistent = mode == 1;
        for ([_]struct { name: []const u8, source: []const u8, symbol: []const u8 }{
            .{ .name = "gui", .source = "apps/gui/main.zig", .symbol = "nano_gui_image" },
            .{ .name = "editor", .source = "apps/gui/editor.zig", .symbol = "nano_editor_image" },
            .{ .name = "calculator", .source = "apps/gui/calculator.zig", .symbol = "nano_calculator_image" },
            .{ .name = "explorer", .source = "apps/gui/explorer.zig", .symbol = "nano_explorer_image" },
        }) |program| {
            const executable = makeProgram(b, user_target, if (persistent) b.fmt("{s}-disk", .{program.name}) else program.name, program.source, guiLinker(b, std.mem.eql(u8, program.name, "editor")));
            const app_options = b.addOptions();
            app_options.addOption(bool, "persistent", persistent);
            app_options.addOption(bool, "preempt_probe", !persistent or preempt_probe);
            app_options.addOption(bool, "gpu_optimized", persistent and gpu_optimized);
            app_options.addOption(bool, "idle_benchmark", persistent and input_irq and idle_benchmark);
            if (std.mem.eql(u8, program.name, "gui")) executable.root_module.addImport("damage", b.createModule(.{.root_source_file=b.path("src/graphics/damage.zig"), .target=user_target, .optimize=.ReleaseSmall}));
            executable.root_module.addOptions("gui_options", app_options);
            app_options.addOption(bool, "busy_probe", false);
            const assembly = embedProgram(b, executable, program.symbol);
            profile.root_module.addAssemblyFile(assembly);
            if (persistent) {
                for ([_]*std.Build.Step.Compile{ low_kernel, tiny_kernel }) |other| other.root_module.addAssemblyFile(assembly);
                const calculator = std.mem.eql(u8, program.name, "calculator");
                busy_kernel.root_module.addAssemblyFile(if (calculator) busyCalculator(b, user_target) else assembly);
            }
        }
    }
    const persistent_install = b.addInstallArtifact(persistent_kernel, .{});
    b.step("persistent-image", "Instalar NanoOS gráfico con FAT16 persistente").dependOn(&persistent_install.step);
    const persistent_run = b.addSystemCommand(&.{ "python3", "tests/persistent_demo.py" });
    persistent_run.addArtifactArg(persistent_kernel);
    persistent_run.stdio = .inherit;
    b.step("persistent", "Escritorio FAT16 con imagen temporal desechable").dependOn(&persistent_run.step);
    const low_install = b.addInstallArtifact(low_kernel, .{});
    b.step("persistent-low-image", "Instalar NanoOS persistente para menos de 1 MiB de RAM").dependOn(&low_install.step);
    const tiny_install = b.addInstallArtifact(tiny_kernel, .{});
    b.step("persistent-tiny-image", "Instalar NanoOS persistente con franjas cortas: 196 KiB de RAM").dependOn(&tiny_install.step);
    const low_run = b.addSystemCommand(&.{ "python3", "tests/persistent_demo.py" });
    low_run.addArtifactArg(low_kernel);
    low_run.addArg("512K");
    low_run.stdio = .inherit;
    b.step("persistent-low", "El mismo escritorio con 512 KiB de RAM").dependOn(&low_run.step);
    const apps_install = b.addInstallArtifact(apps_kernel, .{});
    b.step("apps-image", "Instalar NanoOS con aplicaciones independientes").dependOn(&apps_install.step);
    const apps_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-global", "virtio-mmio.force-legacy=false", "-device", "virtio-gpu-device",
        "-device", "virtio-keyboard-device", "-device", "virtio-mouse-device",
        "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    apps_run.addArtifactArg(apps_kernel);
    apps_run.stdio = .inherit;
    b.step("apps", "Arrancar las aplicaciones gráficas EL0").dependOn(&apps_run.step);
    const storage_kernel = makeKernel(b, base, "nano-storage.elf", .{ .storage = true, .storage_benchmark = storage_benchmark });
    const storage_app = makeProgram(b, user_target, "storage", "apps/storage/main.zig", b.path("apps/shell/linker.ld"));
    const storage_embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    storage_embed.addArtifactArg(storage_app);
    const storage_assembly = storage_embed.addOutputFileArg("storage_image.S");
    storage_embed.addArg("nano_storage_image");
    storage_kernel.root_module.addAssemblyFile(storage_assembly);
    const storage_install = b.addInstallArtifact(storage_kernel, .{});
    b.step("storage-image", "Instalar el kernel FAT16 experimental").dependOn(&storage_install.step);
    const storage_run = b.addSystemCommand(&.{ "python3", "tests/storage_demo.py" });
    storage_run.addArtifactArg(storage_kernel);
    storage_run.stdio = .inherit;
    b.step("storage", "Arrancar shell FAT16 con imagen desechable").dependOn(&storage_run.step);
    const shell_install = b.addInstallArtifact(shell_kernel, .{});
    b.step("shell-image", "Instalar el kernel interactivo independiente").dependOn(&shell_install.step);
    const shell_run = b.addSystemCommand(&.{
        "qemu-system-aarch64", "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53", "-smp", "1", "-m", "32M", "-nic", "none",
        "-display", "none", "-monitor", "none", "-serial", "stdio", "-no-reboot", "-kernel",
    });
    shell_run.addArtifactArg(shell_kernel);
    b.step("shell", "Arrancar la shell EL0 por consola serie").dependOn(&shell_run.step);


    for ([_]*std.Build.Step.Compile{ kernel, probe_kernel, shell_kernel, ipc_kernel, gfx_kernel, desktop_kernel, apps_kernel, persistent_kernel, low_kernel, tiny_kernel, busy_kernel, storage_kernel }) |image| {
        if (mem_asm) image.root_module.addAssemblyFile(b.path("src/arch/aarch64/mem.S"));
        if (symbols) image.root_module.strip = false;
    }

    const run = b.addSystemCommand(&.{
        "qemu-system-aarch64",
        "-machine", "virt-8.2,virtualization=off,secure=off,gic-version=2",
        "-cpu", "cortex-a53",
        "-smp", "1",
        "-m", "32M",
        "-nic", "none",
        "-display", "none",
        "-monitor", "none",
        "-serial", "stdio",
        "-no-reboot",
        "-kernel",
    });
    run.addArtifactArg(kernel);
    b.step("run", "Arrancar NanoOS e imprimir por consola serie").dependOn(&run.step);

    const check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    check.addArtifactArg(kernel);
    b.step("check", "Validar el ELF AArch64 sin ejecutar QEMU").dependOn(&check.step);

    const unit = b.step("unit", "Pruebas nativas del DTB, PMM, MMU, heap, scheduler, protocolo EL0, syscalls, ELF y VFS");
    for ([_][]const u8{ "src/memory/fdt.zig", "src/memory/pmm.zig", "src/memory/zero_page.zig", "src/memory/paging.zig", "src/memory/heap.zig", "src/error_name.zig", "src/scheduler/table.zig", "src/user/protocol.zig", "src/test_vfs.zig", "src/fs/names.zig", "src/user/elf.zig", "apps/shell/line.zig", "src/ipc/mailbox.zig", "src/graphics/raster.zig", "src/graphics/damage.zig", "src/drivers/clock_math.zig", "src/graphics/desktop_abi.zig", "apps/desktop/model.zig", "src/ipc/star.zig", "src/ipc/turns.zig", "apps/gui/protocol.zig", "apps/gui/editor_model.zig", "apps/gui/calc_model.zig", "src/fs/test_fat.zig", "src/fs/test_fat_large.zig", "src/fs/test_fat_replace.zig", "src/fs/test_dma_page.zig" }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = b.graph.host,
            .optimize = .Debug,
        }) });
        const execute = b.addRunArtifact(tests);
        unit.dependOn(&execute.step);
    }
    for ([_]u32{ 24, 11 }) |rows| {
        const frame_options = b.addOptions();
        frame_options.addOption(u32, "strip_rows", rows);
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/graphics/frame.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }) });
        tests.root_module.addOptions("boot_options", frame_options);
        unit.dependOn(&b.addRunArtifact(tests).step);
    }
    const test_step = b.step("test", "Validar ELF, MMU, PMM, heap, scheduler, EL0, syscalls, procesos ELF, VFS, excepciones e IRQ");
    test_step.dependOn(unit);
    const probe_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    probe_check.addArtifactArg(probe_kernel);
    const normal = b.addSystemCommand(&.{ "python3", "tests/boot_smoke.py" });
    normal.addArtifactArg(kernel);
    normal.addArgs(&.{ "32", "normal" });
    normal.step.dependOn(&check.step);
    test_step.dependOn(&normal.step);

    // mem.S sobre QEMU con comprobación de alineación: el host no puede ejecutarlo.
    const mem_module = b.createModule(.{
        .root_source_file = b.path("tests/mem_probe.zig"),
        .target = target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .stack_protector = false,
        .stack_check = false,
        .pic = false,
        .unwind_tables = .none,
    });
    for ([_][]const u8{ "boot.S", "cpu.S", "vectors.S", "mem.S", "fill.S" }) |source|
        mem_module.addAssemblyFile(b.path(b.fmt("src/arch/aarch64/{s}", .{source})));
    const mem_probe = b.addExecutable(.{ .name = "nano-mem-probe.elf", .root_module = mem_module, .linkage = .static });
    mem_probe.entry = .{ .symbol_name = "_start" };
    mem_probe.pie = false;
    mem_probe.link_gc_sections = true;
    mem_probe.link_z_max_page_size = 4096;
    mem_probe.setLinkerScript(linkerScript(b, base));
    const mem_smoke = b.addSystemCommand(&.{ "python3", "tests/mem_smoke.py" });
    mem_smoke.addArtifactArg(mem_probe);
    b.step("mem-test", "Contrastar memset/memcpy/memmove con una referencia y alineación estricta").dependOn(&mem_smoke.step);
    test_step.dependOn(&mem_smoke.step);

    // Las rutinas del kernel como proceso de Linux ARM64: benchmarks/native_arm64.py.
    const native_step = b.step("native-bench", "Instalar el banco de rutinas del kernel para Linux ARM64");
    for ([_]bool{ false, true }) |assembly| {
        const native = b.createModule(.{
            .root_source_file = b.path("src/native_bench.zig"),
            .target = target,
            .optimize = .ReleaseSmall,
            .single_threaded = true,
            .stack_protector = false,
            .stack_check = false,
            .strip = true,
            .unwind_tables = .none,
        });
        const native_options = b.addOptions();
        native_options.addOption(bool, "mem_asm", assembly);
        native.addOptions("bench_options", native_options);
        const frame_options = b.addOptions();
        frame_options.addOption(u32, "strip_rows", 24);
        native.addOptions("boot_options", frame_options);
        native.addImport("editor", b.createModule(.{ .root_source_file = b.path("apps/gui/editor_model.zig") }));
        native.addAssemblyFile(b.path("src/arch/aarch64/fill.S"));
        if (assembly) native.addAssemblyFile(b.path("src/arch/aarch64/mem.S"));
        const native_bench = b.addExecutable(.{ .name = if (assembly) "nano-native-asm" else "nano-native-rt", .root_module = native, .linkage = .static });
        native_step.dependOn(&b.addInstallArtifact(native_bench, .{}).step);
    }

    const shell_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    shell_check.addArtifactArg(shell_kernel);
    const ipc_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    ipc_check.addArtifactArg(ipc_kernel);
    const gfx_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    gfx_check.addArtifactArg(gfx_kernel);
    const desktop_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    desktop_check.addArtifactArg(desktop_kernel);
    const apps_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    apps_check.addArtifactArg(apps_kernel);
    const persistent_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    persistent_check.addArtifactArg(persistent_kernel);
    const storage_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    storage_check.addArtifactArg(storage_kernel);
    const low_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    low_check.addArtifactArg(low_kernel);
    low_check.addArg("low");
    const low_smoke = b.addSystemCommand(&.{ "python3", "tests/persistent_smoke.py" });
    low_smoke.addArtifactArg(low_kernel);
    low_smoke.addArg(if (optimize == .Debug) "768K" else "512K"); // el kernel Debug ocupa 500 KiB
    low_smoke.step.dependOn(&low_check.step);
    test_step.dependOn(&low_smoke.step);
    const tiny_check = b.addSystemCommand(&.{ "python3", "tests/check_elf.py" });
    tiny_check.addArtifactArg(tiny_kernel);
    tiny_check.addArg("low");
    const tiny_smoke = b.addSystemCommand(&.{ "python3", "tests/persistent_smoke.py" });
    tiny_smoke.addArtifactArg(tiny_kernel);
    tiny_smoke.addArg(if (optimize == .Debug) "768K" else "208K"); // arranca con 196; tres páginas de margen
    tiny_smoke.step.dependOn(&tiny_check.step);
    test_step.dependOn(&tiny_smoke.step);
    const busy_smoke = b.addSystemCommand(&.{ "python3", "tests/busy_smoke.py" });
    busy_smoke.addArtifactArg(busy_kernel);
    test_step.dependOn(&busy_smoke.step);
    b.step("busy-smoke", "Una aplicación que no se bloquea no detiene a las demás").dependOn(&busy_smoke.step);
    for ([_][]const u8{ "32", "64" }) |memory| {
        const persistent_smoke = b.addSystemCommand(&.{ "python3", "tests/persistent_smoke.py" });
        persistent_smoke.addArtifactArg(persistent_kernel);
        persistent_smoke.addArg(memory);
        persistent_smoke.step.dependOn(&persistent_check.step);
        test_step.dependOn(&persistent_smoke.step);
        const persistent_fault = b.addSystemCommand(&.{ "python3", "tests/persistent_fault.py" });
        persistent_fault.addArtifactArg(persistent_kernel);
        persistent_fault.addArg(memory);
        persistent_fault.step.dependOn(&persistent_check.step);
        test_step.dependOn(&persistent_fault.step);
        const storage_smoke = b.addSystemCommand(&.{ "python3", "tests/storage_smoke.py" });
        storage_smoke.addArtifactArg(storage_kernel);
        storage_smoke.addArg(memory);
        storage_smoke.step.dependOn(&storage_check.step);
        test_step.dependOn(&storage_smoke.step);
        const apps_smoke = b.addSystemCommand(&.{ "python3", "tests/apps_smoke.py" });
        apps_smoke.addArtifactArg(apps_kernel);
        apps_smoke.addArg(memory);
        apps_smoke.step.dependOn(&apps_check.step);
        test_step.dependOn(&apps_smoke.step);
        const desktop_smoke = b.addSystemCommand(&.{ "python3", "tests/desktop_smoke.py" });
        desktop_smoke.addArtifactArg(desktop_kernel);
        desktop_smoke.addArg(memory);
        desktop_smoke.step.dependOn(&desktop_check.step);
        test_step.dependOn(&desktop_smoke.step);
        const gfx_smoke = b.addSystemCommand(&.{ "python3", "tests/gfx_smoke.py" });
        gfx_smoke.addArtifactArg(gfx_kernel);
        gfx_smoke.addArg(memory);
        gfx_smoke.step.dependOn(&gfx_check.step);
        test_step.dependOn(&gfx_smoke.step);
        const ipc_smoke = b.addSystemCommand(&.{ "python3", "tests/ipc_smoke.py" });
        ipc_smoke.addArtifactArg(ipc_kernel);
        ipc_smoke.addArg(memory);
        if (optimize == .Debug) ipc_smoke.addArg("--debug");
        ipc_smoke.step.dependOn(&ipc_check.step);
        test_step.dependOn(&ipc_smoke.step);
        const interactive = b.addSystemCommand(&.{ "python3", "tests/shell_smoke.py" });
        interactive.addArtifactArg(shell_kernel);
        interactive.addArg(memory);
        interactive.step.dependOn(&shell_check.step);
        test_step.dependOn(&interactive.step);
        const smoke = b.addSystemCommand(&.{ "python3", "tests/boot_smoke.py" });
        smoke.addArtifactArg(probe_kernel);
        smoke.addArg(memory);
        smoke.step.dependOn(&probe_check.step);
        test_step.dependOn(&smoke.step);
    }
}

/// Opciones de arranque, iguales en todas las imágenes.
const Boot = struct {
    reclaim_boot: bool,
    boot_benchmark: bool,
    boot_map_bitmap: bool,
    kernel_base: u64 = 0x40100000,
};
/// Por debajo del primer MiB: exige un DTB sin relleno (tests/compact_dtb.py).
const low_kernel_base = 0x40010000;
/// Lo que distingue a una imagen; cada una nombra solo lo que activa. Los campos
/// de Boot y Features se publican con su nombre en el módulo `boot_options`.
const Features = struct {
    probes: bool = false,
    shell: bool = false,
    ipc: bool = false,
    graphics: bool = false,
    desktop: bool = false,
    apps: bool = false,
    storage: bool = false,
    storage_benchmark: bool = false,
    apps_disk: bool = false,
    input_irq: bool = false,
    input_benchmark: bool = false,
    gpu_optimized: bool = false,
    gpu_benchmark: bool = false,
    idle_tickless: bool = false,
    idle_benchmark: bool = false,
    block_irq: bool = false,
    block_benchmark: bool = false,
    block_timeout_probe: bool = false,
    gpu_irq: bool = false,
    gpu_wait_benchmark: bool = false,
    gpu_timeout_probe: bool = false,
    /// Filas que se pintan de una vez: 24 ocupan ocho páginas con la lista de órdenes; 11, cuatro.
    strip_rows: u32 = 24,
};
const Base = struct { target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, boot: Boot };

/// ELF de usuario como ensamblador que el kernel enlaza por páginas.
fn embedProgram(b: *std.Build, program: *std.Build.Step.Compile, symbol: []const u8) std.Build.LazyPath {
    const embed = b.addSystemCommand(&.{ "python3", "tests/embed_elf.py" });
    embed.addArtifactArg(program);
    const assembly = embed.addOutputFileArg("image.S");
    embed.addArgs(&.{ symbol, "pages" });
    return assembly;
}

fn busyCalculator(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const program = makeProgram(b, target, "calculator-busy", "apps/gui/calculator.zig", guiLinker(b, false));
    const options = b.addOptions();
    options.addOption(bool, "preempt_probe", false);
    options.addOption(bool, "busy_probe", true);
    program.root_module.addOptions("gui_options", options);
    return embedProgram(b, program, "nano_calculator_image");
}

/// Sustituye cada marca, que debe aparecer exactamente las veces indicadas.
fn fillScript(b: *std.Build, template: []const u8, changes: []const struct { []const u8, []const u8, usize }) std.Build.LazyPath {
    var text = template;
    for (changes) |change| {
        std.debug.assert(std.mem.count(u8, text, change[0]) == change[2]);
        text = std.mem.replaceOwned(u8, b.allocator, text, change[0], change[1]) catch @panic("OOM");
    }
    return b.addWriteFiles().add("linker.ld", text);
}

/// Los datos de una aplicación gráfica van en los últimos 64 bytes de su página de
/// pila. El editor guarda el documento entero y necesita una página para él.
fn guiLinker(b: *std.Build, own_page: bool) std.Build.LazyPath {
    return fillScript(b, @embedFile("apps/gui/linker.ld"), &.{
        .{ " DATA_VA;", if (own_page) " 0xfffffffffe004000;" else " 0xfffffffffe1fefc0;", 1 },
        .{ " DATA_VA,", if (own_page) " 0xfffffffffe004000," else " 0xfffffffffe1fefc0,", 1 },
        .{ " DATA_MAX,", if (own_page) " 4096," else " 64,", 1 },
    });
}

fn linkerScript(b: *std.Build, base: Base) std.Build.LazyPath {
    // Sin optimizar, el escritorio persistente llega a usar 16 KiB de pila; en
    // ReleaseSmall usa 7,5 y su cadena de llamadas más larga no pasa de 9.
    const stack = if (base.optimize == .Debug) "32K" else "12K";
    return fillScript(b, @embedFile("src/arch/aarch64/linker.ld"), &.{
        .{ ". = KERNEL_BASE;", b.fmt(". = 0x{x};", .{base.boot.kernel_base}), 1 },
        .{ ". += STACK_SIZE;", b.fmt(". += {s};", .{stack}), 1 },
    });
}

fn makeKernel(b: *std.Build, base: Base, name: []const u8, features: Features) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("src/kernel.zig"),
        .target = base.target,
        .optimize = base.optimize,
        .single_threaded = true,
        .stack_protector = false,
        .stack_check = false,
        .pic = false,
        .unwind_tables = .none,
    });
    const options = b.addOptions();
    inline for (.{ base.boot, features }) |group| {
        inline for (std.meta.fields(@TypeOf(group))) |field| options.addOption(field.type, field.name, @field(group, field.name));
    }
    module.addOptions("boot_options", options);
    module.addAssemblyFile(b.path("src/arch/aarch64/boot.S"));
    module.addAssemblyFile(b.path("src/arch/aarch64/cpu.S"));
    if (features.storage or features.apps_disk or features.storage_benchmark or features.input_benchmark or base.boot.boot_benchmark) module.addAssemblyFile(b.path("src/arch/aarch64/bench_counter.S"));
    module.addAssemblyFile(b.path("src/arch/aarch64/vectors.S"));
    module.addAssemblyFile(b.path("src/arch/aarch64/fp.S"));
    if (features.graphics or features.desktop) module.addAssemblyFile(b.path("src/arch/aarch64/fill.S"));
    if (features.probes) {
        module.addAssemblyFile(b.path("src/arch/aarch64/scheduler_probe.S"));
    }
    if (features.probes or features.shell or features.ipc or features.desktop or features.storage) module.addAssemblyFile(b.path("src/arch/aarch64/user_probe.S"));

    const kernel = b.addExecutable(.{
        .name = name,
        .root_module = module,
        .linkage = .static,
    });
    kernel.entry = .{ .symbol_name = "_start" };
    kernel.pie = false;
    kernel.link_gc_sections = true;
    kernel.link_z_max_page_size = 4096;
    kernel.setLinkerScript(linkerScript(b, base));
    return kernel;

}


fn makeApp(b: *std.Build, target: std.Build.ResolvedTarget) *std.Build.Step.Compile {
    const app = makeProgram(b, target, "hello", "apps/hello/main.zig", b.path("apps/hello/linker.ld"));
    b.installArtifact(app);
    return app;
}

fn makeProgram(b: *std.Build, target: std.Build.ResolvedTarget, name: []const u8, source: []const u8, linker: std.Build.LazyPath) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = .ReleaseSmall,
        .single_threaded = true,
        .stack_check = false,
        .stack_protector = false,
        .strip = true,
        .pic = false,
        .unwind_tables = .none,
    });
    module.addAssemblyFile(b.path("apps/hello/syscall.S"));
    module.addAssemblyFile(b.path("src/arch/aarch64/mem.S"));
    const app = b.addExecutable(.{
        .name = b.fmt("{s}.elf", .{name}),
        .root_module = module,
        .linkage = .static,
    });
    app.entry = .{ .symbol_name = "_start" };
    app.pie = false;
    app.link_gc_sections = true;
    // Lo que se copia solo necesita offsets alineados a 16; lo que se ejecuta en su
    // sitio empieza en el offset 0. Con 4096 el relleno triplicaba la imagen embebida.
    app.link_z_max_page_size = 16;
    app.setLinkerScript(linker);
    return app;
}
