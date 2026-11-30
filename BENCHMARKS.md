# 📈 Benchmarks: La Roca Micro-KV

Mediciones de performance de **La Roca Micro-KV v1.3.0** ejecutadas sobre una única instancia local, en loopback, sin contenedores ni orquestación.

> **Sobre el benchmark anterior:** el reporte original de este documento se corrió con la **primera versión del motor** sobre la máquina de un colega (bare metal, k6 contra Kubernetes con réplicas y quotas de cgroup). Esos datos eran reales, pero corresponden a una versión antigua del motor y a un entorno no disponible para re-mediciones; por eso se mantiene el reporte completo en el [historial de git](https://github.com/BlockmakerCompany/la-roca-micro-kv/commits/main/BENCHMARKS.md) y este documento lo reemplaza con mediciones de la versión actual sobre hardware disponible.

## 🖥️ Entorno de medición (real)

| Componente | Especificación |
| :--- | :--- |
| **Máquina** | Laptop personal (host `Calipso`) |
| **CPU** | Intel Core i5-1135G7 @ 2.40 GHz (Tiger Lake, 4 núcleos / 8 hilos, AVX-512) |
| **RAM** | 22 GiB (compartida con el escritorio y otros procesos) |
| **Disco** | NVMe local (partición raíz al 98% de ocupación) |
| **SO** | Ubuntu (kernel 7.0.0-44-generic, x86_64) |
| **Binario** | `bin/micro_rest` v1.3.0 — ELF64 estático (NASM 3.01 + `ld`) |
| **Runtime** | Zero-libc / Assembly puro (x86_64) |
| **Cliente de carga** | k6 (`/snap/bin/k6`), misma máquina, por loopback |
| **Aislamiento** | Ninguno: sin cgroups, sin límites de CPU/RAM |
| **Log** | `LOG_LEVEL=error` (el log en nivel `trace` agregaría I/O al camino caliente) |

> **Carga ambiente:** durante la sesión la máquina no estaba idle (escritorio gráfico, Docker con contenedores de otros proyectos, ~14 GiB de RAM en uso). Los números son honestos para "máquina de desarrollo con carga ambiente", no para un entorno de laboratorio controlado.

## 🧪 Metodología

- Compilación: `make` (limpia previa), binario estático.
- Servidor: instancia única en `localhost:8090`, base `db/` limpia y proceso reiniciado antes de cada escenario.
- Carga: `tests/stress_test.js` (SWMR showcase): claves repartidas en los 26 shards alfabéticos, mezcla ~80% GET / ~20% POST, keep-alive, pool de 1.040 claves precargadas en el `setup()`.
- Métricas: resumen de k6 + JSON crudo por request (`--out json`) para desglosar códigos de estado; RSS del proceso vía `/proc`; CPU vía `utime`/`stime` acumulados del proceso (incluye todos sus threads).
- Fallos de precarga del `setup()` (resets de transporte al arrancar el servidor, 0–7 de 1.040 según el escenario) dejan claves faltantes que luego generan 404 en los GET. Esos 404 son un artefacto del tester, no del motor; se reportan por separado.

## 🎯 v1.3.0: el fix de `TCP_NODELAY` que cambió la foto

La versión v1.3.0 setea `TCP_NODELAY` en cada socket aceptado. La respuesta HTTP salía como varios `write()` separados y, con Nagle activo, cada segmento esperaba el ACK del anterior: el delayed-ACK de Linux (mínimo 40 ms) imponía un escalón fijo de ~40 ms por respuesta en carga.

| Métrica (1 VU, mismo entorno) | Antes del fix | Después del fix | Δ |
| :--- | :--- | :--- | :--- |
| Throughput | 143 req/s | **2.579 req/s** | **×18** |
| Latencia (mediana) | 0,83 ms | **87 µs** | ×9,5 menor |
| Latencia (p95) | 40,9 ms | **0,80 ms** | ×51 menor |

Todo lo que sigue fue medido con el fix aplicado.

---

## 🚀 Ejecución 01: Baseline (50 VUs, 30 s)

**Objetivo:** piso de performance con concurrencia baja.

| Métrica | Valor |
| :--- | :--- |
| Requests totales | 182.588 |
| **Throughput** | **5.867 req/s** |
| HTTP 200 | 182.505 (99,95%) |
| Errores de transporte | 83 |
| **HTTP 5xx del motor** | **0** |
| Latencia (avg) | 8,1 ms |
| Latencia (mediana) | 107 µs |
| Latencia (p95) | 41,6 ms |
| Latencia (max) | 171 ms |
| RAM del proceso (pico) | 41,7 MB |

---

## ⚠️ Ejecución 02: Saturación (500 VUs, 30 s)

**Objetivo:** medir el comportamiento bajo presión de cola extrema.

| Métrica | Valor |
| :--- | :--- |
| Requests totales | 167.893 |
| **Throughput** | **3.262 req/s** |
| HTTP 200 | 167.826 (99,96%) |
| Errores de transporte | 67 |
| **HTTP 5xx del motor** | **0** |
| Latencia (avg) | 114,2 ms |
| Latencia (mediana) | 131 µs |
| Latencia (p95) | 420 ms |
| Latencia (max) | 20,5 s |
| RAM del proceso (pico) | 38,8 MB |

**Análisis:** con el transporte desbloqueado, 500 VUs procesan 167k requests sin un solo 5xx. La mediana de 131 µs confirma que el motor sigue despachando en microsegundos: el max de 20,5 s es tiempo de espera en el backlog, no trabajo del motor. El throughput baja respecto a 50 VUs porque la capa de aceptación (accept serial + 16 readers) se convierte en el cuello a partir de ~100 VUs.

---

## 📈 Ejecución 03: Rampa escalonada (50 → 800 VUs, 30 s por tramo)

**Objetivo:** ubicar el punto de rendimiento óptimo de concurrencia.

| Tramo | VUs objetivo | Throughput | HTTP 200 |
| :--- | :--- | :--- | :--- |
| 0–30 s | 50 | **5.820 req/s** | 174.544 |
| 30–60 s | 100 | 4.396 req/s | 131.828 |
| 60–90 s | 200 | 4.392 req/s | 131.737 |
| 90–120 s | 400 | 4.420 req/s | 132.581 |
| 120–150 s | 800 | 3.820 req/s | 114.524 |

| Totales de la ejecución | Valor |
| :--- | :--- |
| Requests totales | 699.642 |
| HTTP 200 | 699.378 (99,96%) |
| Errores de transporte | 264 |
| **HTTP 5xx del motor** | **0** |
| Throughput promedio | 3.606 req/s |
| Latencia (mediana / p95 / max) | 104 µs / 278 ms / 19,5 s |
| RAM del proceso (pico) | 147,7 MB |

**Análisis:** el punto dulce está en **baja concurrencia**: ~5.900 req/s con 50 VUs. A partir de ~100 VUs el throughput baja ~25% y se estabiliza (~4.400 req/s) hasta 400 VUs; a 800 VUs cae a ~3.800 req/s. La curva ya no es de "cola infinita" como antes del fix: es el costo de administración de conexiones de la capa de aceptación, que será el próximo cuello a atacar.

---

## ⚖️ Ejecución 04: Estabilidad (200 VUs, 150 s)

**Objetivo:** descartar degradación en el tiempo y presión de disco.

| Métrica | Valor |
| :--- | :--- |
| Requests totales | 541.373 |
| **Throughput (sostenido 150 s)** | **3.444 req/s** |
| HTTP 200 | 538.214 (99,42%) |
| 404 (7 claves faltantes por warmup) | 2.826 |
| Errores de transporte | 333 (0,06%) |
| **HTTP 5xx del motor** | **0** |
| Latencia (avg) | 55,8 ms |
| Latencia (mediana) | 108 µs |
| Latencia (p95) | 200 ms |
| Latencia (max) | 8,3 s |
| RAM del proceso (pico) | 114,3 MB |
| Datos persistidos (`db/`) | 217 MB |

**Análisis:** 541k requests en 2,5 minutos con throughput plano y sin deriva. El 0,58% de fallos se explica casi íntegramente por los 404 de las 7 claves cuyo POST de warmup falló (artefacto del tester); excluyéndolos, el fallo real es 0,06% (resets de transporte en el lado del cliente). El RSS crece hasta 114 MB con 200 conexiones activas y se estabiliza: ahora que el motor atiende de verdad, el footprint escala con el número de conexiones concurrentes, no con el volumen de datos. 217 MB de datos persistidos sin inflado aparente.

---

## 🔥 Costo de CPU por request (campaña dedicada)

Contabilidad de CPU del proceso (`utime` + `stime` de `/proc/<pid>/stat`, incluye los 17 threads) durante 15 s a ~6.300 req/s con 50 VUs:

| Métrica | Valor |
| :--- | :--- |
| Requests servidos | 100.128 |
| CPU consumida | **5,31 s** (0,70 s user + 4,61 s sys) |
| **CPU por request** | **≈ 53 µs/request** |
| Uso de CPU total | ~34% de un núcleo |

**Análisis:** el costo de cómputo por request se mantuvo (~50 µs, parse + B+Tree + WAL `O_DSYNC` + respuesta): lo que cambió con `TCP_NODELAY` no es cuánto trabaja el motor por request, sino que el transporte dejó de interrumpirlo. La mayor parte es tiempo de sistema (syscalls de red + WAL), no código del motor. A ~6.300 req/s el motor usa un tercio de un core, y k6 (el cliente, en la misma máquina) empieza a competir por CPU: el techo real de la instancia probablemente sea mayor medido desde otra máquina.

## 🔍 Hallazgos

1. **`TCP_NODELAY` fue el cuello principal de la v1.2.x:** un escalón de 40 ms (delayed-ACK) en cada respuesta, impuesto por escribir la respuesta en varios `write()`. Corregido en v1.3.0: mediana de ~107 µs en carga y techo de throughput ×9.
2. **Throughput máximo ~5.900-6.300 req/s por instancia**, alcanzado con *poca* concurrencia (~50 VUs); por encima de ~100 VUs la capa de aceptación empieza a pagar sobrecosto (~25% menos throughput).
3. **Cero 5xx en ~1.700.000 requests** acumuladas en las corridas de v1.3.0: el motor no produjo ni una sola respuesta de error interno, ni siquiera a 800 VUs.
4. **Latencia por request de decenas de µs:** mediana de 87-131 µs en todos los escenarios; las colas del backlog explican las colas de latencia bajo alta concurrencia, no el trabajo del motor.
5. **Errores de transporte residuales (0,01-0,06%):** resets concentrados en el arranque (warmup del tester) y algunos bajo presión extrema; del lado del cliente/loopback, no del motor.
6. **Footprint de RAM pequeño y escalable con conexiones:** 39-148 MB en los escenarios más agresivos; sin evidencia de fuga en 2,5 min sostenidos.

## 🏁 Conclusión

Sobre una laptop con carga ambiente, una instancia de **La Roca v1.3.0** (binario estático, sin afinamiento) sostiene **~5.900 req/s con 99,95% de éxito usando un tercio de un core y < 50 MB de RAM**, y ~3.400 req/s sostenidos durante minutos a 200 conexiones concurrentes, siempre con cero errores internos. El fix de una línea (`TCP_NODELAY`) multiplicó por 9 el techo de throughput y bajó la mediana de latencia un orden de magnitud: el motor era rápido, el transporte lo tapaba.

Lo que **este benchmark no mide**: escalado horizontal multi-instancia, red real (no loopback), presión de disco bajo I/O concurrente, y el efecto de quotas de cgroup — el benchmark original (v1.x, en la máquina de un colega, disponible en el historial de git) sí cubrió parte de ese terreno. El siguiente cuello identificado es la capa de aceptación (accept serial + 16 readers), que degrada ~25% el throughput por encima de 100 VUs.

**Lead Architect:** [Fernando Ezequiel Mancuso](https://www.linkedin.com/in/fernando-ezequiel-mancuso-54a2737/)
**Project:** La Roca Micro-KV — *2026*
