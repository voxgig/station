// Generated from spec/config-shape.json by `make sync-shape`. Do not edit.

const configShapeText = r'''
{
  "station": [
    "`$EXACT`",
    1
  ],
  "profiles": {
    "`$CHILD`": {
      "secrets": {
        "providers": "`$LIST`"
      },
      "api": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`",
            [
              "`$CHILD`",
              "`$STRING`"
            ]
          ],
          "resolve": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "capture": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "meta"
            ],
            [
              "`$EXACT`",
              "headers"
            ],
            [
              "`$EXACT`",
              "full"
            ]
          ],
          "policy": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "allow": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "method": [
                    "`$CHILD`",
                    "`$STRING`"
                  ],
                  "op": [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                }
              ],
              "budget": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "concurrency": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$INTEGER`"
                  ],
                  "rps": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$NUMBER`"
                  ]
                }
              ],
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ],
              "mode": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                [
                  "`$EXACT`",
                  "live"
                ],
                [
                  "`$EXACT`",
                  "record"
                ],
                [
                  "`$EXACT`",
                  "replay"
                ],
                [
                  "`$EXACT`",
                  "mock"
                ],
                [
                  "`$EXACT`",
                  "block"
                ]
              ]
            }
          ],
          "agent": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "write": "`$BOOLEAN`"
            }
          ],
          "options": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "after": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "band": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$INTEGER`"
                ]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "sdk": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "package": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "export": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "base": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`"
          ],
          "secret": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$STRING`",
            [
              "`$CHILD`",
              "`$STRING`"
            ]
          ],
          "resolve": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "library"
            ],
            [
              "`$EXACT`",
              "proxy"
            ]
          ],
          "capture": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            [
              "`$EXACT`",
              "meta"
            ],
            [
              "`$EXACT`",
              "headers"
            ],
            [
              "`$EXACT`",
              "full"
            ]
          ],
          "policy": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "allow": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "method": [
                    "`$CHILD`",
                    "`$STRING`"
                  ],
                  "op": [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                }
              ],
              "budget": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                {
                  "concurrency": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$INTEGER`"
                  ],
                  "rps": [
                    "`$NOF`",
                    {
                      "min": 1
                    },
                    "`$NIL`",
                    "`$NUMBER`"
                  ]
                }
              ],
              "hosts": [
                "`$CHILD`",
                "`$STRING`"
              ],
              "mode": [
                "`$NOF`",
                {
                  "min": 1
                },
                "`$NIL`",
                [
                  "`$EXACT`",
                  "live"
                ],
                [
                  "`$EXACT`",
                  "record"
                ],
                [
                  "`$EXACT`",
                  "replay"
                ],
                [
                  "`$EXACT`",
                  "mock"
                ],
                [
                  "`$EXACT`",
                  "block"
                ]
              ]
            }
          ],
          "agent": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            {
              "write": "`$BOOLEAN`"
            }
          ],
          "options": [
            "`$NOF`",
            {
              "min": 1
            },
            "`$NIL`",
            "`$MAP`"
          ],
          "feature": {
            "`$CHILD`": {
              "active": "`$BOOLEAN`",
              "order": {
                "before": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "after": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$STRING`",
                  [
                    "`$CHILD`",
                    "`$STRING`"
                  ]
                ],
                "band": [
                  "`$NOF`",
                  {
                    "min": 1
                  },
                  "`$NIL`",
                  "`$INTEGER`"
                ]
              },
              "`$OPEN`": true
            }
          }
        }
      },
      "feature": {
        "`$CHILD`": {
          "active": "`$BOOLEAN`",
          "order": {
            "before": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$STRING`",
              [
                "`$CHILD`",
                "`$STRING`"
              ]
            ],
            "after": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$STRING`",
              [
                "`$CHILD`",
                "`$STRING`"
              ]
            ],
            "band": [
              "`$NOF`",
              {
                "min": 1
              },
              "`$NIL`",
              "`$INTEGER`"
            ]
          },
          "`$OPEN`": true
        }
      }
    }
  }
}
''';
