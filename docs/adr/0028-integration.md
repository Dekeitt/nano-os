# ADR 0028 — Integrar las optimizaciones ortogonales H25/H26

Estado: propuesto, pendiente de CI conjunta.

Contexto: H25 V2 y H26 parten del mismo H24; H26 está en main y H25
fue probado en rama separada. Cada uno resuelve un coste distinto.

Decisión: commit de fusión con ambos padres, conservar ambas rutas
de referencia mediante flags, sin nueva estructura ni cambio ABI.
Mantener 0026 para H26, reasignar ADR H25 a 0027. Validar en rama
antes de promover. Cuatro repeticiones del A/B normal PMM y tres
pares de perfil global con configuración H26 constante. Mantener
todas las pruebas anteriores. No eliminar validaciones de memoria
protegida ni optimizar por intuición sin un perfil.

Alternativas: descartar H25 porque no domina el arranque (perder el
beneficio ante fragmentación); sobrescribir main con H25 (perder H26);
cambiar asignador/ABI (complejidad sin medida). Rechazadas.

Consecuencias: CI más largo; límite de 20 minutos para la matriz.
H25 no implica por sí mismo mejora global. Promoción condicionada a
la evidencia de [H27](../27-integration.md).
