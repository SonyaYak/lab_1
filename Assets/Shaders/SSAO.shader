Shader "Hidden/SSAO/Template"
{
    SubShader
    {
        Tags { "RenderPipeline" = "UniversalPipeline" }

        Pass
        {
            Name "SSAO Template"
            ZTest Always
            ZWrite Off
            Cull Off

            HLSLPROGRAM
            #pragma vertex Vert
            #pragma fragment Frag
            #pragma target 4.5

            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/Core.hlsl"
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/DeclareDepthTexture.hlsl"
            #include "Packages/com.unity.render-pipelines.universal/ShaderLibrary/DeclareNormalsTexture.hlsl"
            #include "Packages/com.unity.render-pipelines.core/ShaderLibrary/GlobalSamplers.hlsl"

            TEXTURE2D_X(_BlitTexture);

            CBUFFER_START(UnityPerMaterial)
                float _SSAO_Radius;
                float _SSAO_SampleCount;
                float _SSAO_Intensity;
                float _SSAO_DisplayMode;
            CBUFFER_END

            // верхняя граница числа выборок
            #define SSAO_MAX_SAMPLES 64
            // число пи
            #define SSAO_PI 3.14159265359

            struct Attributes
            {
                uint vertexID : SV_VertexID;
            };

            struct Varyings
            {
                float4 positionCS : SV_POSITION;
                float2 uv : TEXCOORD0;
            };

            Varyings Vert(Attributes input)
            {
                Varyings output;
                output.positionCS = GetFullScreenTriangleVertexPosition(input.vertexID);
                output.uv = GetFullScreenTriangleTexCoord(input.vertexID);
                return output;
            }

            float3 ReconstructWorldPosition(float2 uv, float deviceDepth)
            {
                return ComputeWorldSpacePosition(uv, deviceDepth, UNITY_MATRIX_I_VP);
            }

            // ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ

            // Псевдослучайное число [0,1) из номера пикселя: поворачивает набор
            // выборок по-разному в каждом пикселе и превращает "лесенку" в шум.
            float Hash12(float2 p)
            {
                float3 p3 = frac(float3(p.xyx) * 0.1031);
                p3 += dot(p3, p3.yzx + 33.33);
                return frac((p3.x + p3.y) * p3.z);
            }

            // Последовательность Хаммерсли: равномерно
            // распределённые точки в [0,1]^2 при любом числе выборок.
            float2 Hammersley(uint i, uint n)
            {
                uint bits = i;
                bits = (bits << 16u) | (bits >> 16u);
                bits = ((bits & 0x55555555u) << 1u) | ((bits & 0xAAAAAAAAu) >> 1u);
                bits = ((bits & 0x33333333u) << 2u) | ((bits & 0xCCCCCCCCu) >> 2u);
                bits = ((bits & 0x0F0F0F0Fu) << 4u) | ((bits & 0xF0F0F0F0u) >> 4u);
                bits = ((bits & 0x00FF00FFu) << 8u) | ((bits & 0xFF00FF00u) >> 8u);
                float ri = float(bits) * 2.3283064365386963e-10; // 1 / 2^32
                return float2(float(i) / float(n), ri);
            }

            // "В этом пикселе нет геометрии" (небо) с учётом reverse-Z.
            bool IsSkyDepth(float d)
            {
            #if UNITY_REVERSED_Z
                return d <= 1e-6;
            #else
                return d >= 1.0 - 1e-6;
            #endif
            }

            float EvaluateAO(float2 uv, float deviceDepth, float3 normalWS, float3 positionWS)
            {
                // 1. Отсев "пустых" пикселей
                if (IsSkyDepth(deviceDepth))
                    return 1.0;                          // небо — перекрытия нет
                if (dot(normalWS, normalWS) < 1e-6)
                    return 1.0;                          // нормаль не записана — пиксель не трогаем

                float3 N      = normalize(normalWS);
                float  radius = max(_SSAO_Radius, 1e-4);
                uint   count  = (uint)clamp(_SSAO_SampleCount, 1.0, (float)SSAO_MAX_SAMPLES);

                // 2. Базис TBN: мировое пространство -> касательное
                float3 helper = abs(N.y) < 0.999 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
                float3 T = normalize(cross(helper, N));
                float3 B = cross(N, T);
                float3x3 TBN = float3x3(T, B, N);

                // 3. Случайный поворот набора выборок вокруг нормали
                float rotation = Hash12(uv * _ScreenParams.xy) * 2.0 * SSAO_PI;

                float3 camPosWS = _WorldSpaceCameraPos;
                // Порог, чтобы поверхность не затеняла сама себя ("acne").
                // Пропорционален радиусу: чем крупнее масштаб, тем грубее точность глубины.
                float bias = max(radius * 0.05, 0.015);

                float occludedWeight = 0.0;
                float validSamples   = 0.0;

                // 4. Приближение интеграла по полусфере методом Монте-Карло
                for (uint i = 0u; i < count; i++)
                {
                    // 4.1 Направление в полусфере с косинусным распределением:
                    // оно уже содержит множитель (n*w)/pi, поэтому итоговое AO —
                    // это просто среднее по выборкам.
                    float2 xi   = Hammersley(i, count);
                    float  r    = sqrt(xi.x);                      // sqrt => равномерно по диску
                    float  phi  = 2.0 * SSAO_PI * xi.y + rotation; // + поворот пикселя
                    float3 dirT = float3(r * cos(phi), r * sin(phi), sqrt(saturate(1.0 - xi.x)));

                    // 4.2 Длина выборки: часть выборок прижимаем к поверхности,
                    // чтобы точнее ловить контактные затенения (щели, стыки).
                    float  t     = (float(i) + 0.5) / (float)count;
                    float  scale = lerp(0.15, 1.0, t * t);
                    float3 samplePosWS = positionWS + mul(TBN, dirT) * (radius * scale);

                    // 4.3 Проецируем выборку обратно на экран
                    float4 clipPos = TransformWorldToHClip(samplePosWS);
                    if (clipPos.w <= 0.0)
                        continue;
                    float2 sampleUV = clipPos.xy / clipPos.w * 0.5 + 0.5;
                    sampleUV.y = 1.0 - sampleUV.y;

                    // Выборка ушла за пределы экрана — данных о ней нет, пропускаем.
                    if (sampleUV.x < 0.0 || sampleUV.x > 1.0 ||
                        sampleUV.y < 0.0 || sampleUV.y > 1.0)
                        continue;

                    validSamples += 1.0;

                    // 4.4 Читаем глубину сцены в точке выборки
                    float sampleDepth = SampleSceneDepth(sampleUV);
                    if (IsSkyDepth(sampleDepth))
                        continue;                             // там небо — перекрытия нет

                    float3 occluderPosWS = ReconstructWorldPosition(sampleUV, sampleDepth);

                    // 4.5 Тест перекрытия: геометрия сцены ближе к камере, чем наша выборка?
                    float sampleDist   = distance(samplePosWS,    camPosWS);
                    float occluderDist = distance(occluderPosWS,  camPosWS);
                    // высота перекрывателя над касательной плоскостью точки:
                    // всё, что лежит в плоскости самой поверхности, перекрывателем не считается
                    float heightAbove  = dot(occluderPosWS - positionWS, N);
                    float isOccluded   = (occluderDist < sampleDist - bias && heightAbove > bias) ? 1.0 : 0.0;

                    // 4.6 Ограничение радиуса: перекрытие учитываем, если перекрыватель
                    // ближе радиуса; у самой границы радиуса вес плавно уходит в 0,
                    // внутри ~0.8R вес равен 1.
                    float distToOccluder = distance(occluderPosWS, positionWS);
                    float rangeWeight = saturate((radius - distToOccluder) / max(0.2 * radius, 1e-4));

                    occludedWeight += isOccluded * rangeWeight;
                }

                // 5. AO = доля неперекрытых направлений, всегда в [0,1]
                float ao = 1.0 - occludedWeight / max(validSamples, 1.0);
                return saturate(ao);
            }

            half4 Frag(Varyings input) : SV_Target
            {
                float4 source = SAMPLE_TEXTURE2D_X(_BlitTexture, sampler_LinearClamp, input.uv);
                float deviceDepth = SampleSceneDepth(input.uv);
                float3 normalWS = SampleSceneNormals(input.uv);
                float3 positionWS = ReconstructWorldPosition(input.uv, deviceDepth);
                float ao = EvaluateAO(input.uv, deviceDepth, normalWS, positionWS);

                if (_SSAO_DisplayMode > 0.5)
                    return half4(ao, ao, ao, 1.0);

                float effect = lerp(1.0, ao, saturate(_SSAO_Intensity));
                return half4(source.rgb * effect, source.a);
            }
            ENDHLSL
        }
    }
}
